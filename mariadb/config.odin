// A small MariaDB client, just enough for a tool that keeps its data in a database: log in over TLS
// with a user name and password, run one statement at a time, read the rows as text.
//
// It speaks the MySQL client protocol itself and borrows only TLS, from the system's OpenSSL 3, which
// is loaded when a connection is made (so nothing extra is needed to build, or to run without a
// database). A connection without TLS, or to a server whose certificate does not check out against
// ssl-ca, is refused: there is no option to turn that off.
//
// The same folder is in coxswain-of-splorr and anvil-of-splorr; change both together.
package mariadb

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// How to reach the database. Read from a my.cnf-style file so no password is ever on a command line.
Config :: struct {
	host:     string,
	port:     int,
	user:     string,
	password: string,
	database: string,
	ssl_ca:   string, // the certificate (or CA) file the server's certificate must match
}

// Reads the [client] section of an option file: host, port, user, password, database, ssl-ca. All text
// is on `allocator`. Other keys are ignored. problem = "" when the file could be used.
config_load :: proc(path: string, allocator := context.temp_allocator) -> (cfg: Config, problem: string) {
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		return {}, fmt.tprintf("cannot read the database settings %s (%v)", path, err)
	}
	cfg.port = 3306
	section := ""
	text := string(data)
	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if line[0] == '[' {
			section = strings.trim(line, "[]")
			continue
		}
		if section != "client" {
			continue
		}
		key, _, value := strings.partition(line, "=")
		key = strings.trim_space(key)
		value = strings.trim_space(value)
		if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value) - 1] == value[0] {
			value = value[1:len(value) - 1]
		}
		switch key {
		case "host":
			cfg.host = value
		case "port":
			port, ok := strconv.parse_int(value)
			if !ok || port < 1 || port > 65535 {
				return {}, fmt.tprintf("%s has a bad port", path)
			}
			cfg.port = port
		case "user":
			cfg.user = value
		case "password":
			cfg.password = value
		case "database":
			cfg.database = value
		case "ssl-ca", "ssl_ca":
			cfg.ssl_ca = value
		}
	}
	if cfg.host == "" || cfg.user == "" || cfg.database == "" || cfg.ssl_ca == "" {
		return {}, fmt.tprintf("%s needs host, user, password, database and ssl-ca under [client]", path)
	}
	return cfg, ""
}

// A SQL string literal, quoted and escaped. Safe for any text because the connection is utf8mb4 and
// connect sets a sql_mode in which backslash escapes.
literal :: proc(text: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(0, len(text) + len(text) / 8 + 2, allocator)
	strings.write_byte(&b, '\'')
	for i in 0 ..< len(text) {
		switch text[i] {
		case 0:
			strings.write_string(&b, `\0`)
		case '\'':
			strings.write_string(&b, `\'`)
		case '\\':
			strings.write_string(&b, `\\`)
		case:
			strings.write_byte(&b, text[i])
		}
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}
