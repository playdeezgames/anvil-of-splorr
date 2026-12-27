// With --tools it prints the tool reference (Markdown) and exits.
//
// Runs the Anvil as an MCP server over stdio: one JSON-RPC message per line on stdin, one reply per
// line on stdout (diagnostics go to stderr). Usage: anvil_mcp [--dir <folder> | --db <settings>]; file
// names the tools take are relative to that folder (default: the working directory). With --db the worlds
// are kept in a MariaDB database instead; <settings> is a my.cnf-style file (see MCP.md).
//
//     anvil_mcp --db <settings> --import <folder>   copy a folder's worlds in, making the table
//     anvil_mcp --db <settings> --export <folder>   write every world out as a file
//
//     claude mcp add anvil -- ./build/anvil_mcp --dir worlds
package main

import mcp "../mcp_server"
import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"

// The longest message accepted (one line); a world's pixels can make requests large.
MAX_MESSAGE :: 16 << 20

main :: proc() {
	dir, db, import_dir, export_dir := "", "", "", ""
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--version" {
			fmt.println(mcp.SERVER_VERSION)
			return
		}
		if args[i] == "--tools" {
			fmt.print(mcp.tool_reference_markdown())
			return
		}
		if args[i] == "--dir" && i + 1 < len(args) {
			dir = args[i + 1]
			i += 1
		} else if args[i] == "--db" && i + 1 < len(args) {
			db = args[i + 1]
			i += 1
		} else if args[i] == "--import" && i + 1 < len(args) {
			import_dir = args[i + 1]
			i += 1
		} else if args[i] == "--export" && i + 1 < len(args) {
			export_dir = args[i + 1]
			i += 1
		} else {
			usage()
		}
	}
	moving := import_dir != "" || export_dir != ""
	if (db != "" && dir != "") || (moving && db == "") || (import_dir != "" && export_dir != "") {
		usage()
	}
	server: mcp.Server
	mcp.server_init(&server, dir)
	if db != "" {
		mcp.server_use_database(&server, db)
	}
	if moving {
		said, problem: string
		if import_dir != "" {
			said, problem = mcp.worlds_import(&server, import_dir)
		} else {
			said, problem = mcp.worlds_export(&server, export_dir)
		}
		if problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		fmt.println(said)
		return
	}

	reader: bufio.Reader
	bufio.reader_init_with_buf(&reader, os.to_stream(os.stdin), make([]u8, MAX_MESSAGE))
	for {
		line, err := bufio.reader_read_slice(&reader, '\n')
		if len(line) > 0 {
			if reply, ok := mcp.handle_message(&server, line); ok {
				fmt.println(reply)
			}
			free_all(context.temp_allocator)
		}
		if err != nil {
			if err == .Buffer_Full {
				fmt.eprintfln("message longer than %d bytes", MAX_MESSAGE)
			}
			break
		}
	}
	mcp.server_destroy(&server)
}

usage :: proc() -> ! {
	fmt.eprintln("usage: anvil_mcp [--dir <folder> | --db <settings>] | --tools | --version")
	fmt.eprintln("       anvil_mcp --db <settings> --import <folder> | --export <folder>")
	os.exit(2)
}
