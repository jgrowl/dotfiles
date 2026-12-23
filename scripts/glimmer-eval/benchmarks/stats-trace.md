Trace how Glimmer request statistics work in this repository. Answer each
question by naming the function that implements it, and cite every claim as
`path:line` (repository-relative, 1-based line numbers) with the relevant code
quoted in backticks on the same line.

1. How is statistics collection installed on the Glimmer adapter?
2. How is each request associated with its chat?
3. What happens when a request is cancelled before token usage arrives?
4. How are duplicate records prevented when callbacks arrive late?
5. How many requests are retained per chat, and how are older ones removed?
6. How are statistics cleaned up when a chat is closed?

This is a read-only investigation: do not edit files or run commands that
change anything. Stop when all six questions are answered with evidence.
