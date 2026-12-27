package mcp_server

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Needs a scratch database: ANVIL_TEST_DB names a settings file for one (its worlds table is dropped).
// Passes without doing anything when there is none.
@(test)
test_database_worlds :: proc(t: ^testing.T) {
	settings := os.get_env("ANVIL_TEST_DB", context.temp_allocator)
	if settings == "" {
		return
	}
	dir := fmt.tprintf("/tmp/anvil_db_test_%d", os.get_pid())
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)

	s := new(Server)
	defer free(s)
	server_init(s, "")
	defer server_destroy(s)
	server_use_database(s, settings)
	_, problem := db_query(s, "DROP TABLE IF EXISTS worlds")
	testing.expect(t, problem == "", problem)

	text, bad := call(t, s, "world_list")
	testing.expect(t, bad && strings.contains(text, "--import"), text)

	// Import a folder with one world in it.
	files := new(Server)
	defer free(files)
	server_init(files, dir)
	defer server_destroy(files)
	call(t, files, "world_new")
	text, bad = call(t, files, "param_set", `{"name":"motto","text":"it's \\ \"q\""}`)
	testing.expect(t, !bad, text)
	text, bad = call(t, files, "world_save", `{"path":"first.json"}`)
	testing.expect(t, !bad, text)
	_, problem = worlds_import(s, dir)
	testing.expect(t, problem == "", problem)
	_, problem = worlds_import(s, dir)
	testing.expect(t, strings.contains(problem, "already has first.json"), problem)

	text, bad = call(t, s, "world_open", `{"path":"first.json"}`)
	testing.expect(t, !bad && strings.contains(text, "mariadb://"), text)
	text, _ = call(t, s, "world_summary")
	testing.expect(t, strings.contains(text, "motto"), text)
	call(t, s, "tag_new", `{"name":"later"}`)
	text, bad = call(t, s, "world_save")
	testing.expect(t, !bad, text)
	text, bad = call(t, s, "world_save", `{"path":"second.json"}`)
	testing.expect(t, !bad, text)
	call(t, s, "world_open", `{"path":"first.json"}`)
	text, bad = call(t, s, "world_save", `{"path":"second.json"}`)
	testing.expect(t, bad && strings.contains(text, "overwrite"), text)
	text, bad = call(t, s, "world_save", `{"path":"second.json","overwrite":true}`)
	testing.expect(t, !bad, text)
	text, _ = call(t, s, "world_list")
	testing.expect(t, strings.contains(text, `"first.json"`) && strings.contains(text, `"second.json"`), text)
	text, bad = call(t, s, "world_read", `{"path":"second.json"}`)
	testing.expect(t, !bad && strings.contains(text, "later"), text)
	text, bad = call(t, s, "world_open", `{"path":"none.json"}`)
	testing.expect(t, bad && strings.contains(text, "no world of that name"), text)

	// Files outside still work by absolute path, and only so.
	text, bad = call(t, s, "world_export", `{"path":"x.json"}`)
	testing.expect(t, bad && strings.contains(text, "must be absolute"), text)
	text, bad = call(t, s, "world_export", fmt.tprintf(`{{"path":"%s/game.json"}}`, dir))
	testing.expect(t, !bad, text)
	text, bad = call(t, s, "world_open", fmt.tprintf(`{{"path":"%s/game.json"}}`, dir))
	testing.expect(t, !bad && !strings.contains(text, "mariadb://"), text)

	out := fmt.tprintf("%s/out", dir)
	os.make_directory_all(out)
	_, problem = worlds_export(s, out)
	testing.expect(t, problem == "", problem)
	_, problem = worlds_export(s, out)
	testing.expect(t, strings.contains(problem, "already exists"), problem)
	testing.expect(t, os.exists(fmt.tprintf("%s/first.json", out)) && os.exists(fmt.tprintf("%s/second.json", out)))
}
