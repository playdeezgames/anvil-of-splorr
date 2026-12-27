package mcp_server

import "../mariadb"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// Where saved worlds are kept: files in the server's folder, or rows of a MariaDB database (`--db
// <settings file>`). In a database a world is still named like a file ("game.json"), and its row holds
// the same text the file would. Absolute paths are always files, so a world can be brought in from, or
// exported to, a game's repo either way.

MAX_WORLD_NAME :: 190

SCHEMA :: `CREATE TABLE IF NOT EXISTS worlds (name VARCHAR(190) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL PRIMARY KEY, doc LONGTEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL CHECK (JSON_VALID(doc)), saved TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP) ENGINE=InnoDB`

World_Entry :: struct {
	name:     string,
	bytes:    i64,
	modified: i64, // seconds since 1970
}

// Makes the server keep its worlds in the database the settings file describes, instead of a folder.
server_use_database :: proc(s: ^Server, settings: string) {
	delete(s.db)
	s.db = strings.clone(settings)
}

// Is this name (already accepted by resolve_path) a database row rather than a file?
in_database :: proc(s: ^Server, name: string) -> bool {
	return s.db != "" && !strings.has_prefix(name, "/")
}

// Runs one statement on a connection of its own (nothing is held open between calls).
db_query :: proc(s: ^Server, sql: string) -> (rows: [][]string, problem: string) {
	cfg, why := mariadb.config_load(s.db)
	if why != "" {
		return nil, why
	}
	conn, cerr := mariadb.connect(cfg)
	if cerr != "" {
		return nil, cerr
	}
	defer mariadb.close(&conn)
	rows, problem = mariadb.query(&conn, sql)
	if strings.contains(problem, "error 1146") {
		problem = "the database has no worlds table yet: run anvil_mcp --db <settings> --import <folder> once"
	}
	return
}

// Reads a saved world (or other JSON kept beside the worlds). path is what resolve_path made of name.
read_saved :: proc(s: ^Server, name, path: string) -> (data: []u8, problem: string) {
	if !in_database(s, name) {
		read, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {
			return nil, fmt.tprintf("cannot read %s", name)
		}
		return read, ""
	}
	rows, why := db_query(s, fmt.tprintf("SELECT doc FROM worlds WHERE name = %s", mariadb.literal(name)))
	if why != "" {
		return nil, why
	}
	if len(rows) == 0 {
		return nil, fmt.tprintf("cannot read %s: the database has no world of that name", name)
	}
	return transmute([]u8)rows[0][0], ""
}

// Writes a world under name. Without overwrite an existing one is left alone and refused; in a database
// that check and the write are one statement, so two sessions cannot both think the name was free.
write_saved :: proc(s: ^Server, name, path, text: string, overwrite: bool) -> (problem: string) {
	taken := fmt.tprintf("%s already exists: pass overwrite true to replace it", name)
	if !in_database(s, name) {
		if !overwrite && os.exists(path) {
			return taken
		}
		if err := os.write_entire_file(path, transmute([]u8)text); err != nil {
			return fmt.tprintf("cannot write %s", name)
		}
		return ""
	}
	if len(name) > MAX_WORLD_NAME {
		return fmt.tprintf("the name is longer than %d characters", MAX_WORLD_NAME)
	}
	_, problem = db_query(s, fmt.tprintf("INSERT INTO worlds (name, doc) VALUES (%s, %s)%s", mariadb.literal(name), mariadb.literal(text), overwrite ? " ON DUPLICATE KEY UPDATE doc = VALUES(doc), saved = CURRENT_TIMESTAMP" : ""))
	if strings.contains(problem, "error 1062") {
		return taken
	}
	return
}

// The saved worlds in name order, and where they are ("place").
list_saved :: proc(s: ^Server) -> (entries: []World_Entry, place, problem: string) {
	out := make([dynamic]World_Entry, context.temp_allocator)
	if s.db == "" {
		dir := s.dir == "" ? "." : s.dir
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil {
			return nil, "", fmt.tprintf("cannot read the folder %s", dir)
		}
		for info in infos {
			if info.type == .Regular && strings.has_suffix(info.name, ".json") {
				append(&out, World_Entry{info.name, info.size, i64(time.to_unix_seconds(info.modification_time))})
			}
		}
		return out[:], absolute_path(dir), ""
	}
	rows, why := db_query(s, "SELECT name, OCTET_LENGTH(doc), UNIX_TIMESTAMP(saved) FROM worlds ORDER BY name")
	if why != "" {
		return nil, "", why
	}
	for r in rows {
		bytes, _ := strconv.parse_i64(r[1], 10)
		saved, _ := strconv.parse_i64(r[2], 10)
		append(&out, World_Entry{r[0], bytes, saved})
	}
	return out[:], saved_place(s, "", ""), ""
}

// Where a saved world is, for a tool's answer: a file's absolute path, or the database and row.
saved_place :: proc(s: ^Server, name, path: string) -> string {
	if s.db == "" || (name != "" && !in_database(s, name)) {
		return absolute_path(path)
	}
	cfg, _ := mariadb.config_load(s.db)
	return fmt.tprintf("mariadb://%s/%s%s%s", cfg.host, cfg.database, name == "" ? "" : "/worlds/", name)
}

// --- Moving worlds -----------------------------------------------------------------------------

// Creates the table if needed and copies every .json in a folder into it. A name the database already
// has is refused before anything is written. The files are only read, and keep their times.
worlds_import :: proc(s: ^Server, dir: string) -> (said: string, problem: string) {
	if _, problem = db_query(s, SCHEMA); problem != "" {
		return
	}
	from := Server{dir = dir}
	files, _, why := list_saved(&from)
	if why != "" {
		return "", why
	}
	there, _, lerr := list_saved(s)
	if lerr != "" {
		return "", lerr
	}
	for f in files {
		for e in there {
			if e.name == f.name {
				return "", fmt.tprintf("the database already has %s; nothing was imported", f.name)
			}
		}
	}
	for f in files {
		data, rerr := read_saved(&from, f.name, fmt.tprintf("%s/%s", dir, f.name))
		if rerr != "" {
			return "", rerr
		}
		_, werr := db_query(s, fmt.tprintf("INSERT INTO worlds (name, doc, saved) VALUES (%s, %s, FROM_UNIXTIME(%d))", mariadb.literal(f.name), mariadb.literal(string(data)), f.modified))
		if werr != "" {
			return "", fmt.tprintf("%s: %s", f.name, werr)
		}
	}
	return fmt.tprintf("imported %d worlds", len(files)), ""
}

// Writes every world in the database to a file in a folder, for a backup or to go back to --dir. Refuses
// before writing anything if one of the files exists.
worlds_export :: proc(s: ^Server, dir: string) -> (said: string, problem: string) {
	worlds, _, why := list_saved(s)
	if why != "" {
		return "", why
	}
	for w in worlds {
		if os.exists(fmt.tprintf("%s/%s", dir, w.name)) {
			return "", fmt.tprintf("%s/%s already exists; nothing was written", dir, w.name)
		}
	}
	to := Server{dir = dir}
	for w in worlds {
		data, rerr := read_saved(s, w.name, "")
		if rerr != "" {
			return "", rerr
		}
		if werr := write_saved(&to, w.name, fmt.tprintf("%s/%s", dir, w.name), string(data), false); werr != "" {
			return "", werr
		}
	}
	return fmt.tprintf("wrote %d worlds to %s", len(worlds), dir), ""
}
