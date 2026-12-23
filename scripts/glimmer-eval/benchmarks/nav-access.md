Trace how Glimmer decides whether `read_numbered` may read a file in this
repository without asking for approval, and what it refuses. Answer each
question by naming the functions involved, and cite every claim as
`path:line` (repository-relative, 1-based line numbers) with the relevant
code quoted in backticks on the same line.

1. Which chats may use the navigation tools, and how is the project root
   they read from chosen and checked on each call?
2. Which paths, or parts of paths, are refused before any file is opened?
3. What size limit applies to a file that navigation reads?
4. How does the general read_file approval policy take part in this
   decision, and what does that policy check?
5. If the user approves a read_numbered prompt for a path the policy would
   not allow automatically, is the file read? Why or why not?
6. Does read_numbered read the open editor buffer or the file on disk, and
   what happens with unsaved changes or a buffer that failed to load?

This is a read-only investigation: do not edit files or run commands that
change anything. Stop when all six questions are answered with evidence.
