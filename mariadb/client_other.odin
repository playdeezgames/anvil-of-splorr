#+build !linux
package mariadb

Conn :: struct {}

connect :: proc(cfg: Config) -> (c: Conn, problem: string) {
	return {}, "the database store is only built for Linux; use --dir"
}

query :: proc(c: ^Conn, sql: string, allocator := context.temp_allocator) -> (rows: [][]string, problem: string) {
	return nil, "no database connection"
}

close :: proc(c: ^Conn) {}
