-- ~/.config/nvim/lua/plugins/codecompanion.lua
-- CodeCompanion setup. Glimmer (local model) integration lives in
-- lua/config/glimmer/init.lua.

local error_win
local error_buf

local glimmer = require 'config.glimmer'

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
-- lazy.nvim plugin specification
-----------------------------------------------------------------------

return {
  'olimorris/codecompanion.nvim',

  dependencies = {
    'nvim-lua/plenary.nvim',
    'nvim-treesitter/nvim-treesitter',
  },

  ---------------------------------------------------------------------
  -- CodeCompanion setup
  ---------------------------------------------------------------------

  config = function(_, opts)
    require('codecompanion').setup(opts)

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

    -- Glimmer patches of CodeCompanion internals (agent prompt, MCP).
    glimmer.install()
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
    -- Glimmer autocmds and commands
    -------------------------------------------------------------------

    glimmer.setup()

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
    -- Diagnostic commands
    -------------------------------------------------------------------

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
        glimmer.open_chat()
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
          return glimmer.adapter()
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

          -- Browser tools ask in a Glimmer chat that has taken in
          -- external content (config.glimmer.trust); otherwise unchanged.
          tool_defaults = {
            require_approval_before = glimmer.approval('mcp', nil),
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
            return glimmer.system_prompt(ctx)
          end,
        },

        -----------------------------------------------------------------
        -- Tool registration and approval policy
        -----------------------------------------------------------------

        tools = glimmer.register_tools {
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
              require_approval_before = glimmer.approval('read_file', true),
            },
          },

          ['grep_search'] = {
            opts = {
              require_approval_before = glimmer.approval('grep_search', true),
            },
          },

          ['file_search'] = {
            opts = {
              require_approval_before = glimmer.approval('file_search', nil),
            },
          },

          ['get_changed_files'] = {
            opts = {
              require_approval_before = glimmer.approval('get_changed_files', nil),
            },
          },

          ['get_diagnostics'] = {
            opts = {
              require_approval_before = glimmer.approval('get_diagnostics', nil),
            },
          },

          ['run_command'] = {
            opts = {
              require_approval_before = glimmer.approval('run_command', true),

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

          -- Network tools: unchanged until a Glimmer chat takes in
          -- external content, then they ask (config.glimmer.trust).
          ['fetch_webpage'] = {
            opts = {
              require_approval_before = glimmer.approval('fetch_webpage', nil),
            },
          },

          ['web_search'] = {
            opts = {
              require_approval_before = glimmer.approval('web_search', nil),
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
          -- Glimmer chats load only relevant language groups; see
          -- config.glimmer rules_enabled and rule_groups.
          enabled = function(chat)
            return glimmer.rules_enabled(chat)
          end,

          autoload = function()
            return glimmer.rule_groups { glimmer = false }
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
