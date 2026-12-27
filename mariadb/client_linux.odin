#+build linux
package mariadb

import "core:c"
import "core:crypto/hash"
import "core:dynlib"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"

TIMEOUT_SECONDS :: 20 // for connecting and for any single read or write
MAX_PACKET :: 0xFFFFFF // a statement or a row must fit in one protocol packet (16 MB)
UTF8MB4 :: 45

CLIENT_LONG_PASSWORD :: 0x1
CLIENT_LONG_FLAG :: 0x4
CLIENT_CONNECT_WITH_DB :: 0x8
CLIENT_PROTOCOL_41 :: 0x200
CLIENT_SSL :: 0x800
CLIENT_TRANSACTIONS :: 0x2000
CLIENT_SECURE_CONNECTION :: 0x8000
CLIENT_PLUGIN_AUTH :: 0x80000

Conn :: struct {
	fd:     linux.Fd,
	opened: bool,
	ctx:    rawptr, // SSL_CTX
	ssl:    rawptr, // SSL; nil until TLS is up
	seq:    u8,
	broken: bool, // an I/O or protocol failure: the connection cannot be used again
}

// --- OpenSSL -----------------------------------------------------------------------------------

@(private)
Ssl_Api :: struct {
	TLS_client_method:             proc "c" () -> rawptr,
	SSL_CTX_new:                   proc "c" (method: rawptr) -> rawptr,
	SSL_CTX_free:                  proc "c" (ctx: rawptr),
	SSL_CTX_load_verify_locations: proc "c" (ctx: rawptr, file, path: cstring) -> c.int,
	SSL_CTX_set_verify:            proc "c" (ctx: rawptr, mode: c.int, callback: rawptr),
	SSL_CTX_ctrl:                  proc "c" (ctx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long,
	SSL_new:                       proc "c" (ctx: rawptr) -> rawptr,
	SSL_free:                      proc "c" (ssl: rawptr),
	SSL_set_fd:                    proc "c" (ssl: rawptr, fd: c.int) -> c.int,
	SSL_set1_host:                 proc "c" (ssl: rawptr, host: cstring) -> c.int,
	SSL_connect:                   proc "c" (ssl: rawptr) -> c.int,
	SSL_get_verify_result:         proc "c" (ssl: rawptr) -> c.long,
	SSL_read:                      proc "c" (ssl: rawptr, buf: rawptr, num: c.int) -> c.int,
	SSL_write:                     proc "c" (ssl: rawptr, buf: rawptr, num: c.int) -> c.int,
	SSL_shutdown:                  proc "c" (ssl: rawptr) -> c.int,
	__handle:                      dynlib.Library,
}

@(private)
ssl_api: Ssl_Api
@(private)
ssl_ready: bool
@(private)
ssl_once: sync.Once

@(private)
load_ssl :: proc() -> bool {
	sync.once_do(&ssl_once, proc() {
		count, ok := dynlib.initialize_symbols(&ssl_api, "libssl.so.3")
		ssl_ready = ok && count >= 15
		// A server that goes away mid-write must be an error to report, not a signal that ends the program.
		posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	})
	return ssl_ready
}

// --- Connecting --------------------------------------------------------------------------------

// Connects, checks the server's certificate and logs in. problem = "" on success; otherwise nothing is
// left open. The caller closes the connection.
connect :: proc(cfg: Config) -> (conn: Conn, problem: string) {
	if !load_ssl() {
		return {}, "OpenSSL 3 (libssl.so.3) is needed for the database store and could not be loaded"
	}
	conn, problem = open(cfg)
	if problem != "" {
		close(&conn)
		return {}, fmt.tprintf("database %s on %s:%d: %s", cfg.database, cfg.host, cfg.port, problem)
	}
	return conn, ""
}

@(private)
open :: proc(cfg: Config) -> (conn: Conn, problem: string) {
	address, is_ip := net.parse_ip4_address(cfg.host)
	if !is_ip {
		ep, err := net.resolve_ip4(fmt.tprintf("%s:%d", cfg.host, cfg.port))
		if err != nil {
			return conn, fmt.tprintf("cannot find the host (%v)", err)
		}
		address = ep.address.(net.IP4_Address)
	}
	fd, serr := linux.socket(.INET, .STREAM, {.CLOEXEC}, .TCP)
	if serr != .NONE {
		return conn, fmt.tprintf("no socket (%v)", serr)
	}
	conn.fd, conn.opened = fd, true
	limit := linux.Time_Val{seconds = TIMEOUT_SECONDS}
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.SNDTIMEO, &limit) // (Linux applies this to connect too)
	linux.setsockopt(fd, linux.SOL_SOCKET, linux.Socket_Option.RCVTIMEO, &limit)
	one: i32 = 1
	linux.setsockopt(fd, linux.SOL_TCP, linux.Socket_TCP_Option.NODELAY, &one)
	target := linux.Sock_Addr_In {
		sin_family = .INET,
		sin_port   = u16be(cfg.port),
		sin_addr   = transmute([4]u8)address,
	}
	if err := linux.connect(fd, &target); err != .NONE {
		return conn, fmt.tprintf("cannot connect (%v)", err)
	}

	hello, herr := read_packet(&conn)
	if herr != "" {
		return conn, herr
	}
	if len(hello) > 0 && hello[0] == 0xFF {
		return conn, server_error(hello)
	}
	salt, capabilities, gerr := parse_greeting(hello)
	if gerr != "" {
		return conn, gerr
	}
	if capabilities & CLIENT_SSL == 0 {
		return conn, "the server does not offer TLS, so nothing was sent"
	}

	flags: u32 = CLIENT_LONG_PASSWORD | CLIENT_LONG_FLAG | CLIENT_CONNECT_WITH_DB | CLIENT_PROTOCOL_41 | CLIENT_SSL | CLIENT_TRANSACTIONS | CLIENT_SECURE_CONNECTION | CLIENT_PLUGIN_AUTH
	login := make([dynamic]u8, context.temp_allocator)
	put_u32(&login, flags)
	put_u32(&login, MAX_PACKET)
	append(&login, UTF8MB4)
	for _ in 0 ..< 23 {
		append(&login, 0)
	}
	if !write_packet(&conn, login[:]) { // the TLS request is the login packet cut short here
		return conn, "the connection dropped"
	}
	if err := start_tls(&conn, cfg, is_ip); err != "" {
		return conn, err
	}

	append(&login, cfg.user)
	append(&login, 0)
	token := password_token(cfg.password, salt)
	append(&login, u8(len(token)))
	append(&login, ..token)
	append(&login, cfg.database)
	append(&login, 0)
	append(&login, "mysql_native_password")
	append(&login, 0)
	if !write_packet(&conn, login[:]) {
		return conn, "the connection dropped"
	}
	reply, rerr := read_packet(&conn)
	if rerr != "" {
		return conn, rerr
	}
	if len(reply) > 0 && reply[0] == 0xFE { // the account's method differs from our guess, or a new salt
		plugin, rest := cut_zero(reply[1:])
		if string(plugin) != "mysql_native_password" {
			return conn, fmt.tprintf("the account signs in with %s; only mysql_native_password is supported", string(plugin))
		}
		if len(rest) < 20 {
			return conn, "a malformed login reply"
		}
		if !write_packet(&conn, password_token(cfg.password, rest[:20])) {
			return conn, "the connection dropped"
		}
		reply, rerr = read_packet(&conn)
		if rerr != "" {
			return conn, rerr
		}
	}
	if len(reply) == 0 || reply[0] != 0 {
		return conn, server_error(reply)
	}
	// Strict, so text that does not fit is an error rather than cut short; and no NO_BACKSLASH_ESCAPES,
	// which `literal` relies on.
	_, problem = query(&conn, "SET SESSION sql_mode='STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION', time_zone='+00:00'")
	return conn, problem
}

@(private)
start_tls :: proc(conn: ^Conn, cfg: Config, is_ip: bool) -> string {
	api := &ssl_api
	SSL_VERIFY_PEER :: 1
	SSL_CTRL_SET_MIN_PROTO_VERSION :: 123
	TLS1_2 :: 0x0303
	conn.ctx = api.SSL_CTX_new(api.TLS_client_method())
	if conn.ctx == nil {
		return "TLS could not be started"
	}
	if api.SSL_CTX_ctrl(conn.ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2, nil) != 1 {
		return "TLS 1.2 could not be required"
	}
	if api.SSL_CTX_load_verify_locations(conn.ctx, strings.clone_to_cstring(cfg.ssl_ca, context.temp_allocator), nil) != 1 {
		return fmt.tprintf("cannot use the certificate file %s", cfg.ssl_ca)
	}
	api.SSL_CTX_set_verify(conn.ctx, SSL_VERIFY_PEER, nil)
	ssl := api.SSL_new(conn.ctx)
	if ssl == nil {
		return "TLS could not be started"
	}
	// (OpenSSL 3 takes an IP address here too, and checks it against the certificate's addresses)
	if api.SSL_set1_host(ssl, strings.clone_to_cstring(cfg.host, context.temp_allocator)) != 1 || api.SSL_set_fd(ssl, c.int(conn.fd)) != 1 {
		api.SSL_free(ssl)
		return "TLS could not be set up"
	}
	if api.SSL_connect(ssl) != 1 {
		why := api.SSL_get_verify_result(ssl)
		api.SSL_free(ssl)
		if why != 0 {
			return fmt.tprintf("the server's certificate was not accepted (OpenSSL verify code %d)", why)
		}
		return "the TLS handshake failed"
	}
	conn.ssl = ssl
	return ""
}

close :: proc(conn: ^Conn) {
	if conn.ssl != nil {
		if !conn.broken {
			conn.seq = 0
			write_packet(conn, []u8{1}) // COM_QUIT
			ssl_api.SSL_shutdown(conn.ssl)
		}
		ssl_api.SSL_free(conn.ssl)
	}
	if conn.ctx != nil {
		ssl_api.SSL_CTX_free(conn.ctx)
	}
	if conn.opened {
		linux.close(conn.fd)
	}
	conn^ = {}
}

// --- Statements --------------------------------------------------------------------------------

// Runs one statement. rows holds the result set as text (NULL reads as ""), or nothing for a statement
// without one. After an I/O failure the connection is unusable and every later call fails.
query :: proc(conn: ^Conn, sql: string, allocator := context.temp_allocator) -> (rows: [][]string, problem: string) {
	if conn.ssl == nil || conn.broken {
		return nil, "the database connection is lost"
	}
	if len(sql) + 1 >= MAX_PACKET {
		return nil, "the data is too large for one statement (16 MB)"
	}
	message := make([]u8, len(sql) + 1, context.temp_allocator)
	message[0] = 3 // COM_QUERY
	copy(message[1:], sql)
	conn.seq = 0
	if !write_packet(conn, message) {
		return nil, "the database connection was lost"
	}
	head: []u8
	if head, problem = read_packet(conn); problem != "" {
		return nil, problem
	}
	if len(head) == 0 {
		conn.broken = true
		return nil, "a malformed reply"
	}
	switch head[0] {
	case 0x00:
		return nil, ""
	case 0xFF:
		return nil, server_error(head)
	case 0xFB:
		conn.broken = true
		return nil, "the server asked for a local file; refused"
	}
	rest := head
	columns, _, ok := take_length(&rest)
	if !ok {
		conn.broken = true
		return nil, "a malformed reply"
	}
	for _ in 0 ..< columns {
		if _, problem = read_packet(conn); problem != "" { // the column's description is not needed
			return nil, problem
		}
	}
	if _, problem = read_packet(conn); problem != "" { // EOF after the columns
		return nil, problem
	}
	out := make([dynamic][]string, allocator)
	for {
		packet: []u8
		if packet, problem = read_packet(conn); problem != "" {
			return nil, problem
		}
		if len(packet) > 0 && packet[0] == 0xFE && len(packet) < 9 {
			return out[:], ""
		}
		if len(packet) > 0 && packet[0] == 0xFF {
			return nil, server_error(packet)
		}
		row := make([]string, int(columns), allocator)
		for &cell in row {
			length, is_null, good := take_length(&packet)
			if !good || length > u64(len(packet)) {
				conn.broken = true
				return nil, "a malformed row"
			}
			if !is_null {
				cell = strings.clone(string(packet[:length]), allocator)
				packet = packet[length:]
			}
		}
		append(&out, row)
	}
}

// --- Packets -----------------------------------------------------------------------------------

@(private)
read_exact :: proc(conn: ^Conn, buf: []u8) -> bool {
	got := 0
	for got < len(buf) {
		n := 0
		if conn.ssl != nil {
			n = int(ssl_api.SSL_read(conn.ssl, raw_data(buf[got:]), c.int(min(len(buf) - got, 1 << 30))))
		} else {
			count, err := linux.recv(conn.fd, buf[got:], {})
			if err == .EINTR {
				continue
			}
			n = err == .NONE ? count : 0
		}
		if n <= 0 {
			conn.broken = true
			return false
		}
		got += n
	}
	return true
}

// One whole packet's payload, on the temp allocator (joined when the server split a large one).
@(private)
read_packet :: proc(conn: ^Conn) -> (payload: []u8, problem: string) {
	whole: [dynamic]u8
	whole.allocator = context.temp_allocator
	for {
		head: [4]u8
		if !read_exact(conn, head[:]) {
			return nil, "the database connection was lost or timed out"
		}
		length := int(head[0]) | int(head[1]) << 8 | int(head[2]) << 16
		if head[3] != conn.seq {
			conn.broken = true
			return nil, "replies out of step"
		}
		conn.seq += 1
		start := len(whole)
		resize(&whole, start + length)
		if !read_exact(conn, whole[start:]) {
			return nil, "the database connection was lost or timed out"
		}
		if length < MAX_PACKET {
			return whole[:], ""
		}
	}
}

@(private)
write_packet :: proc(conn: ^Conn, payload: []u8) -> bool {
	buf := make([]u8, len(payload) + 4, context.temp_allocator)
	buf[0], buf[1], buf[2], buf[3] = u8(len(payload)), u8(len(payload) >> 8), u8(len(payload) >> 16), conn.seq
	conn.seq += 1
	copy(buf[4:], payload)
	for len(buf) > 0 {
		n := 0
		if conn.ssl != nil {
			n = int(ssl_api.SSL_write(conn.ssl, raw_data(buf), c.int(len(buf))))
		} else {
			count, err := linux.send(conn.fd, buf, {.NOSIGNAL})
			if err == .EINTR {
				continue
			}
			n = err == .NONE ? count : 0
		}
		if n <= 0 {
			conn.broken = true
			return false
		}
		buf = buf[n:]
	}
	return true
}

@(private)
parse_greeting :: proc(p: []u8) -> (salt: []u8, capabilities: u32, problem: string) {
	BAD :: "this does not look like a MariaDB server"
	if len(p) < 1 || p[0] != 10 {
		return nil, 0, BAD
	}
	_, rest := cut_zero(p[1:])
	// thread id 4, salt 8, filler 1, capabilities 2, charset 1, status 2, capabilities 2, salt length 1, reserved 10, salt 12
	if len(rest) < 43 {
		return nil, 0, BAD
	}
	capabilities = u32(rest[13]) | u32(rest[14]) << 8 | u32(rest[18]) << 16 | u32(rest[19]) << 24
	salt = make([]u8, 20, context.temp_allocator)
	copy(salt[:8], rest[4:12])
	copy(salt[8:], rest[31:43])
	return salt, capabilities, ""
}

// mysql_native_password: SHA1(password) XOR SHA1(salt + SHA1(SHA1(password))).
@(private)
password_token :: proc(password: string, salt: []u8) -> []u8 {
	if password == "" {
		return nil
	}
	once := hash.hash_bytes(.Insecure_SHA1, transmute([]u8)password, context.temp_allocator)
	twice := hash.hash_bytes(.Insecure_SHA1, once, context.temp_allocator)
	salted: [40]u8
	copy(salted[:20], salt)
	copy(salted[20:], twice)
	token := hash.hash_bytes(.Insecure_SHA1, salted[:], context.temp_allocator)
	for &b, i in token {
		b ~= once[i]
	}
	return token
}

@(private)
server_error :: proc(p: []u8) -> string {
	if len(p) < 3 || p[0] != 0xFF {
		return "an unexpected reply from the server"
	}
	text := string(p[3:])
	if len(text) >= 6 && text[0] == '#' {
		text = text[6:]
	}
	return fmt.tprintf("%s (error %d)", text, int(p[1]) | int(p[2]) << 8)
}

@(private)
cut_zero :: proc(p: []u8) -> (head, rest: []u8) {
	for b, i in p {
		if b == 0 {
			return p[:i], p[i + 1:]
		}
	}
	return p, nil
}

@(private)
put_u32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

// Takes a length-encoded integer off the front of p.
@(private)
take_length :: proc(p: ^[]u8) -> (value: u64, is_null, ok: bool) {
	if len(p) == 0 {
		return 0, false, false
	}
	first := p[0]
	size := 0
	switch first {
	case 0xFB:
		p^ = p[1:]
		return 0, true, true
	case 0xFC:
		size = 2
	case 0xFD:
		size = 3
	case 0xFE:
		size = 8
	case 0xFF:
		return 0, false, false
	case:
		p^ = p[1:]
		return u64(first), false, true
	}
	if len(p) < 1 + size {
		return 0, false, false
	}
	for i in 0 ..< size {
		value |= u64(p[1 + i]) << uint(8 * i)
	}
	p^ = p[1 + size:]
	return value, false, true
}
