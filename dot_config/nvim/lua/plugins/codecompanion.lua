-- ~/.config/nvim/lua/plugins/codecompanion.lua
-- CodeCompanion and Glimmer chats. Navigation tools live in lua/config/glimmer_navigation.lua.

local error_win
local error_buf

local navigation = require('config.glimmer_navigation')


-----------------------------------------------------------------------
-- Error handling
-----------------------------------------------------------------------

local function error_text(value)
  if type(value) == 'string' then
    local ok, decoded = pcall(vim.json.decode, value)

    if ok and type(decoded) == 'table' then
      return error_text(decoded)
    end

    return value
  end

  if type(value) == 'table' then
    if value.body ~= nil then
      return error_text(value.body)
    elseif value.error ~= nil then
      return error_text(value.error)
    elseif value.stderr ~= nil then
      return error_text(value.stderr)
    elseif value.message ~= nil then
      local message = tostring(value.message)

      if value.code ~= nil and value.code ~= vim.NIL then
        message = message .. '\nCode: ' .. tostring(value.code)
      end

      if value.type ~= nil and value.type ~= vim.NIL then
        message = message .. '\nType: ' .. tostring(value.type)
      end

      return message
    end

    return vim.inspect(value)
  end

  return tostring(value or 'Unknown request error')
end

local function show_error(message)
  message = tostring(message)

  vim.schedule(function()
    vim.g.codecompanion_last_error = message

    vim.api.nvim_echo({ { message, 'ErrorMsg' } }, true, {})

    if not error_buf or not vim.api.nvim_buf_is_valid(error_buf) then
      error_buf = vim.api.nvim_create_buf(false, true)

      vim.bo[error_buf].bufhidden = 'wipe'
      vim.bo[error_buf].swapfile = false
    end

    vim.bo[error_buf].modifiable = true

    vim.api.nvim_buf_set_lines(
      error_buf,
      0,
      -1,
      false,
      vim.split(message .. '\n\nPress q or Esc to close.', '\n', {
        plain = true,
      })
    )

    vim.bo[error_buf].modifiable = false

    if error_win and vim.api.nvim_win_is_valid(error_win) then
      return
    end

    local width = math.max(1, math.min(90, vim.o.columns - 4))
    local height = math.max(1, math.min(18, vim.o.lines - 6))

    error_win = vim.api.nvim_open_win(error_buf, true, {
      relative = 'editor',
      width = width,
      height = height,
      row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
      col = math.max(0, math.floor((vim.o.columns - width) / 2)),
      style = 'minimal',
      border = 'rounded',
      title = ' CodeCompanion request failed ',
      title_pos = 'center',
    })

    vim.wo[error_win].wrap = true
    vim.wo[error_win].linebreak = true

    local function close()
      if error_win and vim.api.nvim_win_is_valid(error_win) then
        vim.api.nvim_win_close(error_win, true)
      end

      error_win = nil
    end

    vim.keymap.set('n', 'q', close, {
      buffer = error_buf,
      silent = true,
    })

    vim.keymap.set('n', '<Esc>', close, {
      buffer = error_buf,
      silent = true,
    })
  end)
end

-----------------------------------------------------------------------
-- Existing Glimmer approval policy
-----------------------------------------------------------------------

local function glimmer_hook(tool_name, original)
  return function(tool, tools)
    return require('config.glimmer_tools').approval_hook(tool_name, original)(tool, tools)
  end
end

-----------------------------------------------------------------------
-- Glimmer context budget
-----------------------------------------------------------------------

-- Working budget for CodeCompanion context management in Glimmer chats:
-- tool results older than three user turns are cleared from 52K tokens
-- (65%) and the chat is compacted by Glimmer from 68K tokens (85%).
-- Tune here; the llama.cpp server limit is unaffected.
local GLIMMER_WORKING_CONTEXT = 80000

-- The server is configured for 524,288 tokens; keep generation headroom.
local GLIMMER_MAX_PROMPT_TOKENS = 500000

-----------------------------------------------------------------------
-- Rule groups
-----------------------------------------------------------------------

-- True when the file exists, is at most 8 MiB, and contains `needle`.
local function file_contains(path, needle)
  local stat = vim.uv.fs_stat(path)

  if not stat or stat.type ~= 'file' or stat.size > 8 * 1024 * 1024 then
    return false
  end

  local ok, lines = pcall(vim.fn.readfile, path)

  return ok and table.concat(lines, '\n'):find(needle, 1, true) ~= nil
end

-- Rule groups for a new chat, in load order. Other adapters keep every
-- language group. Glimmer gets rust only inside a Cargo project and
-- leptos only when that project's lockfile or manifest names leptos,
-- so unrelated work (for example this Lua configuration) does not
-- carry about 30 KB of irrelevant Rust and Leptos rules per request.
local function rule_groups(opts)
  local cwd = vim.fn.getcwd()
  local groups = { 'global', 'coding' }
  local rust, leptos = true, true

  if opts.glimmer then
    local home = vim.uv.fs_realpath(vim.fn.expand '~')
    local cargo = vim.fs.root(cwd, 'Cargo.toml')

    rust = cargo ~= nil and vim.uv.fs_realpath(cargo) ~= home
    leptos = rust and (file_contains(cargo .. '/Cargo.lock', 'name = "leptos"') or file_contains(cargo .. '/Cargo.toml', 'leptos'))
  end

  if rust then
    groups[#groups + 1] = 'rust'
  end

  if leptos then
    groups[#groups + 1] = 'leptos'
  end

  groups[#groups + 1] = 'project'

  if cwd:find('urania', 1, true) then
    groups[#groups + 1] = 'urania'
  end

  if cwd:find('kleio', 1, true) then
    groups[#groups + 1] = 'kleio'
  end

  return groups
end

-----------------------------------------------------------------------
-- lazy.nvim plugin specification
-----------------------------------------------------------------------

return {
  'olimorris/codecompanion.nvim',

  dependencies = {
    'nvim-lua/plenary.nvim',
    'nvim-treesitter/nvim-treesitter',
  },

  ---------------------------------------------------------------------
  -- CodeCompanion setup and agent system prompt integration
  ---------------------------------------------------------------------

  config = function(_, opts)
    local extend = opts.interactions.chat.opts.system_prompt

    local cc = require 'codecompanion'

    cc.setup(opts)

    -- Markdown prompt compatibility correction: wrap parser.messages
    -- only when the installed CodeCompanion truncates H1/H2 drafts.
    -- The wrapper is verified behaviorally before activation and can
    -- be disabled with vim.g.codecompanion_parser_compat = false.
    -- `install()` defers itself out of textlock when lazy.nvim invokes
    -- this config from a key mapping, so the buffer-mutating probes
    -- cannot raise E565; the installation completes on the main event
    -- loop before the first submission.
    local parser_compat = require('config.codecompanion_parser')

    parser_compat.install()
    parser_compat.define_command()

    -- The built-in agent group can suppress the standard chat system
    -- prompt. Preserve its original instructions and append the Glimmer
    -- instructions when that suppression is active.
    local agent = require('codecompanion.config').interactions.chat.tools.groups.agent

    local original = agent.system_prompt

    agent.system_prompt = function(group, ctx)
      local base = original(group, ctx)

      local adapter = ctx and ctx.adapter

      local name = type(adapter) == 'table' and adapter.name or adapter

      if name ~= 'glimmer' or not agent.opts.ignore_system_prompt then
        return base
      end

      return extend {
        adapter = {
          name = 'glimmer',
        },

        default_system_prompt = base,
      }
    end

    -- Glimmer chats do not attach MCP server tools automatically: the
    -- default firefox-devtools server adds 37 browser tools (about 20 KB
    -- of schemas) to every request. Servers still start globally, so a
    -- Glimmer chat can opt in with @{mcp:<server>}. Other adapters are
    -- unchanged. Skipping here, rather than removing the group later,
    -- matters: ToolRegistry:remove_group clears the agent group's
    -- ignore_system_prompt flag and re-adds the standard system prompt.
    local chat_helpers = require 'codecompanion.interactions.chat.helpers'
    local start_mcp_servers = chat_helpers.start_mcp_servers

    if type(start_mcp_servers) == 'function' then
      chat_helpers.start_mcp_servers = function(chat, ...)
        if navigation.allowed_adapter(chat) then
          return
        end

        return start_mcp_servers(chat, ...)
      end
    end

    -------------------------------------------------------------------
    -- Verify the actual chat system message
    -------------------------------------------------------------------

    vim.api.nvim_create_user_command('GlimmerPromptCheck', function()
      local chat = cc.buf_get_chat(vim.api.nvim_get_current_buf())

      if not chat then
        print 'Run inside a CodeCompanion chat.'
        return
      end

      local parts = {}

      for _, m in ipairs(chat.messages or {}) do
        if m.role == 'system' and type(m.content) == 'string' then
          parts[#parts + 1] = m.content
        end
      end

      local s = table.concat(parts, '\n')

      local function has(text)
        return text ~= '' and s:find(text, 1, true) ~= nil
      end

      vim.print {
        adapter = chat.adapter.name,
        bytes = #s,

        agent = has 'You are an automated coding agent',

        markdown = has(require('config.glimmer_tools').instructions() or ''),

        regex = has 'is_regexp',

        navigation = has 'use project_map for layout',

        snapshot = has 'Project snapshot (filtered)',
      }
    end, {
      force = true,
    })
  end,

  init = function()
    -------------------------------------------------------------------
    -- Persistent provider/model label
    -------------------------------------------------------------------

    _G.CodeCompanionModelLabel = function()
      local winid = tonumber(vim.g.statusline_winid)
      local bufnr

      if winid and vim.api.nvim_win_is_valid(winid) then
        bufnr = vim.api.nvim_win_get_buf(winid)
      else
        bufnr = vim.api.nvim_get_current_buf()
      end

      local metadata = (_G.codecompanion_chat_metadata or {})[bufnr]

      local adapter = metadata and metadata.adapter

      if not adapter then
        return ' CodeCompanion '
      end

      return string.format(' %s | %s ', tostring(adapter.name or 'unknown'), tostring(adapter.model or 'default'))
    end

    local ui_group = vim.api.nvim_create_augroup('CodeCompanionModelLabel', { clear = true })

    vim.api.nvim_create_autocmd({ 'FileType', 'BufWinEnter' }, {
      group = ui_group,

      callback = function()
        if vim.bo.filetype == 'codecompanion' then
          vim.wo.winbar = '%{%v:lua.CodeCompanionModelLabel()%}'
        end
      end,
    })

    -------------------------------------------------------------------
    -- Glimmer tool-call statistics
    -------------------------------------------------------------------

    -- Count finished tool calls per Glimmer chat for :GlimmerStats. The
    -- orchestrator sets tools.status for this call before firing the
    -- event. Only a SHA-256 digest of the name and arguments is passed
    -- on, to detect identical repeated calls; arguments are not stored.
    vim.api.nvim_create_autocmd('User', {
      pattern = 'CodeCompanionToolFinished',
      group = vim.api.nvim_create_augroup('GlimmerToolStats', { clear = true }),

      callback = function(args)
        local data = args.data or {}

        if type(data.name) ~= 'string' or type(data.bufnr) ~= 'number' then
          return
        end

        local ok, chat = pcall(require('codecompanion').buf_get_chat, data.bufnr)

        if not ok or not navigation.allowed_adapter(chat) then
          return
        end

        local digest_ok, digest = pcall(vim.fn.sha256, data.name .. '\0' .. vim.inspect(data.args or {}))
        local status = chat.tools and chat.tools.status

        pcall(require('config.glimmer_stats').record_tool, data.bufnr, data.name, status ~= 'error', digest_ok and digest or nil)
      end,
    })

    -------------------------------------------------------------------
    -- Chat-level error handling
    -------------------------------------------------------------------

    local error_group = vim.api.nvim_create_augroup('CodeCompanionErrors', { clear = true })

    vim.api.nvim_create_autocmd('User', {
      pattern = 'CodeCompanionChatCreated',
      group = error_group,

      callback = function(args)
        local bufnr = args.data and args.data.bufnr

        if not bufnr then
          return
        end

        local chat = require('codecompanion').buf_get_chat(bufnr)

        navigation.bind(chat)

        -- Drop retained request statistics when the chat is
        -- permanently destroyed, so they cannot outlive the buffer.
        if chat then
          chat:add_callback('on_closed', function(c)
            local ok, stats = pcall(require, 'config.glimmer_stats')

            if ok and type(stats) == 'table' and type(stats.clear) == 'function' then
              pcall(stats.clear, c.bufnr)
            end
          end)

          -- Size of each tool output added to a Glimmer chat, for
          -- :GlimmerStats. Reads the output's length only and never
          -- modifies it (CodeCompanion reads the table back afterwards).
          chat:add_callback('on_tool_output', function(c, output)
            if navigation.allowed_adapter(c) and type(output) == 'table' and type(output.tool) == 'string' and type(output.content) == 'string' then
              pcall(require('config.glimmer_stats').record_tool_output, c.bufnr, output.tool, #output.content)
            end
          end)
        end

        if not chat or type(chat.add_callback) ~= 'function' then
          return
        end

        chat:add_callback('on_completed', function(_, result)
          if type(result) == 'table' and result.status == 'error' then
            show_error('CodeCompanion request failed:\n\n' .. error_text(result.error))
          end
        end)
      end,
    })

    -------------------------------------------------------------------
    -- Glimmer adapter approval mode
    -------------------------------------------------------------------

    vim.api.nvim_create_autocmd('User', {
      pattern = 'CodeCompanionChatAdapter',

      group = vim.api.nvim_create_augroup('CodeCompanionGlimmerApprovals', { clear = true }),

      callback = function(args)
        require('config.glimmer_tools').on_chat_adapter(args)
      end,
    })

    -------------------------------------------------------------------
    -- Diagnostic commands
    -------------------------------------------------------------------

    vim.api.nvim_create_user_command('GlimmerOutputCheck', function()
      local chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())

      if not navigation.allowed_adapter(chat) then
        print 'Run inside a Glimmer chat.'
        return
      end

      vim.print(navigation.output_report(chat))
    end, {
      desc = 'Check Glimmer output delivery',
      force = true,
    })

    vim.api.nvim_create_user_command('GlimmerNavCheck', function(cmd)
      navigation.check(cmd.args)
    end, {
      desc = 'Check Glimmer navigation with an optional Rust path',
      nargs = '?',
      force = true,
    })

    vim.api.nvim_create_user_command('GlimmerStats', function()
      local chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())

      if not navigation.allowed_adapter(chat) then
        print 'Run inside a Glimmer chat.'
        return
      end

      local ok, report = pcall(require('config.glimmer_instrumentation').format_report, chat.bufnr)

      if not ok then
        print 'Request statistics are unavailable.'
        return
      end

      -- Long reports overflow the message area, so open a scratch
      -- buffer below; q closes it and the buffer is wiped when hidden.
      local lines = vim.split(report, '\n', { plain = true })

      vim.cmd 'botright new'

      local buf = vim.api.nvim_get_current_buf()

      vim.bo[buf].buftype = 'nofile'
      vim.bo[buf].bufhidden = 'wipe'
      vim.bo[buf].swapfile = false
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
      vim.bo[buf].modifiable = false
      pcall(vim.api.nvim_buf_set_name, buf, 'glimmer-stats-' .. chat.bufnr .. '-' .. buf)
      vim.api.nvim_win_set_height(0, math.min(#lines + 1, math.max(5, math.floor(vim.o.lines / 3))))
      vim.keymap.set('n', 'q', '<cmd>close<cr>', { buffer = buf, nowait = true, desc = 'Close Glimmer statistics' })
    end, {
      desc = 'Show request statistics for the current Glimmer chat',
      force = true,
    })

    vim.api.nvim_create_user_command('GlimmerStatsClear', function()
      local chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())

      if not navigation.allowed_adapter(chat) then
        print 'Run inside a Glimmer chat.'
        return
      end

      local ok, stats = pcall(require, 'config.glimmer_stats')

      if not ok or type(stats) ~= 'table' or type(stats.clear) ~= 'function' then
        print 'Request statistics are unavailable.'
        return
      end

      local removed = stats.clear(chat.bufnr)

      print(string.format('Cleared %d request statistic(s) for this chat.', removed))
    end, {
      desc = 'Clear request statistics for the current Glimmer chat',
      force = true,
    })

    vim.api.nvim_create_user_command('CodeCompanionTestError', function()
      show_error('TEST: OpenAI request failed: HTTP 429\n\n' .. 'This is a local display test. No API request was made.\n' .. 'Code: insufficient_quota')
    end, {
      desc = 'Test the CodeCompanion error window',
      force = true,
    })

    vim.api.nvim_create_user_command('CodeCompanionLastError', function()
      if vim.g.codecompanion_last_error then
        show_error(vim.g.codecompanion_last_error)
      else
        vim.notify('No CodeCompanion error has been captured in this session.', vim.log.levels.INFO, { title = 'CodeCompanion' })
      end
    end, {
      desc = 'Reopen the last CodeCompanion error',
      force = true,
    })
  end,

  ---------------------------------------------------------------------
  -- Key mappings
  ---------------------------------------------------------------------

  keys = {
    {
      '<leader>mx',
      '<cmd>CodeCompanionActions<cr>',
      mode = { 'n', 'v' },
      desc = 'AI prompt actions',
    },

    {
      '<leader>mt',
      '<cmd>CodeCompanionChat Toggle<cr>',
      mode = 'n',
      desc = 'AI prompt chat',
    },

    {
      '<leader>mN',
      '<cmd>CodeCompanionChat<cr>',
      mode = 'n',
      desc = 'New AI chat with OpenAI',
    },

    {
      '<leader>mo',
      '<cmd>CodeCompanionChat adapter=ollama model=qwen3-coder:30b-48k<cr>',
      mode = 'n',
      desc = 'New AI chat with Qwen on Ollama',
    },

    {
      '<leader>mc',
      '<cmd>CodeCompanionChat adapter=claude_code<cr>',
      mode = 'n',
      desc = 'New AI chat with Claude Code',
    },

    {
      '<leader>mG',
      '<cmd>CodeCompanionChat adapter=gemini<cr>',
      mode = 'n',
      desc = 'New AI chat with Gemini (HTTP API)',
    },

    {
      '<leader>mA',
      '<cmd>CodeCompanionChat adapter=gemini_cli<cr>',
      mode = 'n',
      desc = 'New AI chat with Gemini CLI (ACP)',
    },

    {
      '<leader>mg',

      function()
        local previous = vim.api.nvim_get_current_buf()

        require('codecompanion').chat {
          params = {
            adapter = 'glimmer',
          },

          approval_mode = 'ask',
        }

        navigation.prefill(previous)
      end,

      mode = 'n',
      desc = 'New AI chat with Glimmer (local, glimmer start)',
    },

    {
      '<leader>mi',
      '<cmd>CodeCompanion<cr>',
      mode = { 'n', 'v' },
      desc = 'AI prompt inline',
    },
  },

  ---------------------------------------------------------------------
  -- CodeCompanion configuration
  ---------------------------------------------------------------------

  opts = {
    adapters = {
      -----------------------------------------------------------------
      -- ACP adapters
      -----------------------------------------------------------------

      acp = {
        claude_code = function()
          return require('codecompanion.adapters').extend('claude_code', {
            defaults = {
              mcpServers = 'inherit_from_config',
            },
          })
        end,

        gemini_cli = function()
          return require('codecompanion.adapters').extend('gemini_cli', {
            defaults = {
              auth_method = 'gemini-api-key',
              mcpServers = 'inherit_from_config',
            },

            env = {
              GEMINI_API_KEY = 'GEMINI_API_KEY',
            },
          })
        end,
      },

      -----------------------------------------------------------------
      -- HTTP adapters
      -----------------------------------------------------------------

      http = {
        ---------------------------------------------------------------
        -- OpenAI Responses
        ---------------------------------------------------------------

        openai_responses = function()
          local adapters = require 'codecompanion.adapters'

          local ok, base = pcall(require, 'codecompanion.adapters.http.openai_responses')

          if not ok then
            base = require 'codecompanion.adapters.http.openai'
          end

          local adapter = adapters.extend(base, {})
          local lifecycle = adapter.handlers.lifecycle

          local original_on_exit = lifecycle.on_exit

          lifecycle.on_exit = function(self, args)
            local response = type(args) == 'table' and (args.data or args)

            local status = response and tonumber(response.status)

            if status and status >= 400 then
              show_error(string.format('OpenAI request failed: HTTP %d\n\n%s', status, error_text(response.body)))
            end

            if original_on_exit then
              return original_on_exit(self, args)
            end
          end

          return adapter
        end,

        ---------------------------------------------------------------
        -- Google Gemini
        ---------------------------------------------------------------

        gemini = function()
          local adapters = require 'codecompanion.adapters'
          local base = require 'codecompanion.adapters.http.gemini'

          local adapter = adapters.extend(base, {
            env = {
              api_key = 'GEMINI_API_KEY',
            },
          })

          local lifecycle = adapter.handlers and adapter.handlers.lifecycle

          local original_on_exit = lifecycle and lifecycle.on_exit

          if lifecycle then
            lifecycle.on_exit = function(self, args)
              local response = type(args) == 'table' and (args.data or args)

              local status = response and tonumber(response.status)

              if status and status >= 400 then
                show_error(string.format('Gemini request failed: HTTP %d\n\n%s', status, error_text(response.body)))
              end

              if original_on_exit then
                return original_on_exit(self, args)
              end
            end
          end

          return adapter
        end,

        ---------------------------------------------------------------
        -- Ollama on Durendal
        ---------------------------------------------------------------

        ollama = function()
          return require('codecompanion.adapters').extend('ollama', {
            env = {
              url = 'http://durendal:11434',
            },

            schema = {
              model = {
                default = 'qwen3-coder:30b-48k',
              },
            },
          })
        end,

        ---------------------------------------------------------------
        -- Muse Glimmer on Durendal
        ---------------------------------------------------------------

        glimmer = function()
          local adapter = require('codecompanion.adapters').extend('openai_compatible', {
            name = 'glimmer',
            formatted_name = 'Glimmer',

            env = {
              url = 'http://127.0.0.1:18080',
              chat_url = '/v1/chat/completions',
              models_endpoint = '/v1/models',
              api_key = 'file:~/.config/codecompanion/glimmer-api-key',
            },

            opts = {
              stream = true,
              tools = true,
              vision = false,
            },

            schema = {
              model = {
                default = 'muse-glimmer-1.5',

                -- llama.cpp lists bare model ids, so CodeCompanion would
                -- know no context window and never run its context
                -- management for Glimmer. context_window is a working
                -- budget, not the server limit: CodeCompanion clears tool
                -- results older than three user turns at 65% of it and
                -- compacts the chat at 85%. max_prompt_tokens is the real
                -- server limit minus generation headroom; CodeCompanion
                -- refuses to send above it. A fixed list also avoids
                -- querying /v1/models.
                choices = {
                  ['muse-glimmer-1.5'] = {
                    formatted_name = 'Muse-Glimmer 1.5',

                    meta = {
                      context_window = GLIMMER_WORKING_CONTEXT,
                      max_prompt_tokens = GLIMMER_MAX_PROMPT_TOKENS,
                    },
                  },
                },
              },
            },
          })

          -- Request statistics: install the proven opts.request hook
          -- (idempotent). The handler wraps the actions of the default
          -- Client:request exactly once and restores the hook even on
          -- error; only Glimmer adapters carry it.
          require('config.glimmer_instrumentation').install_request_handler(adapter)

          return adapter
        end,
      },
    },

    -------------------------------------------------------------------
    -- Display
    -------------------------------------------------------------------

    display = {
      chat = {
        show_settings = false,
      },
    },

    -------------------------------------------------------------------
    -- MCP servers
    -------------------------------------------------------------------

    mcp = {
      servers = {
        ['firefox-devtools'] = {
          cmd = {
            'npx',
            '-y',
            '@mozilla/firefox-devtools-mcp@latest',
            '--connect-existing',
            '--marionette-port',
            '2828',
          },
        },
      },

      opts = {
        default_servers = {
          'firefox-devtools',
        },
      },
    },

    -------------------------------------------------------------------
    -- Interactions
    -------------------------------------------------------------------

    interactions = {
      chat = {
        keymaps = {
          close = false,
        },

        adapter = {
          name = 'openai_responses',
          model = 'gpt-5.5',
        },

        opts = {
          system_prompt = function(ctx)
            local adapter = ctx.adapter

            if adapter and adapter.name == 'glimmer' then
              local extra = require('config.glimmer_tools').instructions()

              local ok, brief = pcall(navigation.brief)

              return ctx.default_system_prompt .. '\n\n' .. (extra or '') .. (ok and '\n\n' .. brief or '')
            end

            return ctx.default_system_prompt
          end,
        },

        -----------------------------------------------------------------
        -- Tool registration and approval policy
        -----------------------------------------------------------------

        tools = navigation.register {
          opts = {
            default_tools = {
              'agent',
            },

            approval_mode = 'auto',
            auto_submit_success = true,
            auto_submit_errors = true,
          },

          ['read_file'] = {
            opts = {
              require_approval_before = glimmer_hook('read_file', true),
            },
          },

          ['grep_search'] = {
            opts = {
              require_approval_before = glimmer_hook('grep_search', true),
            },
          },

          ['file_search'] = {
            opts = {
              require_approval_before = glimmer_hook('file_search', nil),
            },
          },

          ['get_changed_files'] = {
            opts = {
              require_approval_before = glimmer_hook('get_changed_files', nil),
            },
          },

          ['get_diagnostics'] = {
            opts = {
              require_approval_before = glimmer_hook('get_diagnostics', nil),
            },
          },

          ['run_command'] = {
            opts = {
              require_approval_before = glimmer_hook('run_command', true),

              safe_commands = {
                'pwd',
                'ls',
                'git status',
                'git diff',
                'cargo test',
                'cargo check',
                'cargo build',
                'cargo clippy',
                'cargo fmt',
              },
            },
          },

          ['delete_file'] = {
            opts = {
              protect = true,
            },
          },
        },
      },

      inline = {
        adapter = {
          name = 'openai_responses',
          model = 'gpt-5.5',
        },
      },

      cmd = {
        adapter = {
          name = 'openai_responses',
          model = 'gpt-5.5',
        },
      },
    },

    -------------------------------------------------------------------
    -- Rules and project instructions
    -------------------------------------------------------------------

    rules = {
      global = {
        description = 'General coding preferences',

        files = {
          vim.fn.expand '~/.config/nvim/ai/codecompanion/global.md',
        },
      },

      coding = {
        description = 'General software-development workflow and standards',

        files = {
          vim.fn.expand '~/.config/nvim/ai/codecompanion/coding.md',
        },
      },

      rust = {
        description = 'Rust conventions',

        files = {
          vim.fn.expand '~/.config/nvim/ai/codecompanion/rust.md',
        },
      },

      leptos = {
        description = 'Leptos, wasm, and UI conventions',

        files = {
          vim.fn.expand '~/.config/nvim/ai/codecompanion/leptos.md',
        },
      },

      project = {
        description = 'Repository-local project instructions',

        files = {
          'AGENTS.md',
          'CLAUDE.md',
          '.codecompanion/rules.md',
          '.codecompanion/project.md',
          '.github/copilot-instructions.md',
        },
      },

      urania = {
        description = 'Urania astrology app rules',

        files = {
          '.codecompanion/urania.md',
        },
      },

      kleio = {
        description = 'Kleio genealogy/data rules',

        files = {
          '.codecompanion/kleio.md',
        },
      },

      opts = {
        chat = {
          -- Other adapters load every autoload group. Glimmer chats load
          -- the language groups only for projects that use them (see
          -- rule_groups) and add them here, because autoload() is not
          -- told which adapter the chat uses. Any failure falls back to
          -- CodeCompanion loading the full autoload set.
          enabled = function(chat)
            if not navigation.allowed_adapter(chat) then
              return true
            end

            local ok, err = pcall(function()
              local rules = require 'codecompanion.interactions.shared.rules'
              local groups = require('codecompanion.config').rules

              for _, name in ipairs(rule_groups { glimmer = true }) do
                local group = groups[name]

                if group then
                  rules.add_to_chat_from_config(chat, {
                    name = name,
                    opts = group.opts,
                    parser = group.parser,
                    files = group.files,
                  })
                end
              end
            end)

            if not ok then
              vim.notify('Glimmer rules fallback (loading all groups): ' .. tostring(err), vim.log.levels.WARN)
              return true
            end

            return false
          end,

          autoload = function()
            return rule_groups { glimmer = false }
          end,
        },
      },
    },

    -------------------------------------------------------------------
    -- Logging
    -------------------------------------------------------------------

    -- Keep at WARN. DEBUG can expose request credentials.
    opts = {
      log_level = 'WARN',
    },
  },
}
