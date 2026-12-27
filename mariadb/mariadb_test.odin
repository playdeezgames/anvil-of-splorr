package mariadb

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_config :: proc(t: ^testing.T) {
	path := fmt.tprintf("/tmp/mariadb_config_test_%d.cnf", os.get_pid())
	defer os.remove(path)
	write :: proc(path, text: string) {
		_ = os.write_entire_file(path, transmute([]u8)text)
	}
	write(path, "# c\n[mysqld]\nuser=no\n[client]\nhost = 10.0.0.1\nuser=u\npassword=\"a=b#c\"\ndatabase=d\nssl-ca=/x.pem\nssl-verify-server-cert\n")
	cfg, problem := config_load(path)
	testing.expect(t, problem == "", problem)
	testing.expect(t, cfg.host == "10.0.0.1" && cfg.port == 3306 && cfg.user == "u" && cfg.password == "a=b#c" && cfg.database == "d" && cfg.ssl_ca == "/x.pem")
	write(path, "[client]\nhost=h\nuser=u\ndatabase=d\n")
	_, problem = config_load(path)
	testing.expect(t, strings.contains(problem, "ssl-ca"), "a certificate is required")
	_, problem = config_load("/nonexistent.cnf")
	testing.expect(t, problem != "")
}

@(test)
test_literal :: proc(t: ^testing.T) {
	testing.expect_value(t, literal("a'b\\c\x00é\n"), "'a\\'b\\\\c\\0é\n'")
}

// Needs a server: MARIADB_TEST_DB names a settings file for an empty scratch database.
@(test)
test_live :: proc(t: ^testing.T) {
	path := os.get_env("MARIADB_TEST_DB", context.temp_allocator)
	if path == "" {
		return
	}
	cfg, problem := config_load(path)
	testing.expect(t, problem == "", problem)
	c, cerr := connect(cfg)
	testing.expect(t, cerr == "", cerr)
	defer close(&c)
	rows, err := query(&c, "SHOW STATUS LIKE 'Ssl_version'")
	testing.expect(t, err == "" && len(rows) == 1 && strings.has_prefix(rows[0][1], "TLSv1."), err)

	nasty := "it's \\ \"q\" \x00 é 🐑\n%s"
	rows, err = query(&c, fmt.tprintf("SELECT %s, NULL, '', 42", literal(nasty)))
	testing.expect(t, err == "" && len(rows) == 1 && len(rows[0]) == 4, err)
	testing.expect(t, rows[0][0] == nasty && rows[0][1] == "" && rows[0][2] == "" && rows[0][3] == "42")

	for size in ([]int{250, 251, 65535, 65536, 3_000_000}) { // the edges of each length encoding, and many TLS records
		big := strings.repeat("x", size, context.temp_allocator)
		rows, err = query(&c, fmt.tprintf("SELECT %s, 'end'", literal(big)))
		testing.expect(t, err == "" && len(rows) == 1 && rows[0][0] == big && rows[0][1] == "end", err)
	}
	_, err = query(&c, "SELECT nonsense FROM nowhere")
	testing.expect(t, strings.contains(err, "error "), "a bad statement reports the server's error")
	rows, err = query(&c, "SELECT 1")
	testing.expect(t, err == "" && len(rows) == 1, "and the connection goes on working")

	bad := cfg
	bad.password = "wrong"
	_, err = connect(bad)
	testing.expect(t, strings.contains(err, "error 1045"), err)
	bad = cfg
	bad.ssl_ca = "/etc/hostname"
	_, err = connect(bad)
	testing.expect(t, strings.contains(err, "certificate"), err)
	bad = cfg
	bad.port = 1
	_, err = connect(bad)
	testing.expect(t, strings.contains(err, "cannot connect"), err)
}
