-- Offline tests. Run under `nvim --clean` with the real `vim` global cleared
-- first (the header in run.sh does this), so these stubs replace it; the test
-- dofiles the source plugin file and the extracted config.glimmer_navigation.
assert(vim == nil, 'Run under nvim --clean with vim cleared first (see run.sh).')
local nav_path=(arg and arg[2]) or 'dot_config/nvim/lua/config/glimmer_navigation.lua'
local root='/work/m'
local wd=root
local files={['/work/m']='directory',['/work/m/src']='directory',['/work/m/src/a.rs']='file',['/work/m/src/b.rs']='file',
  ['/work/m/src/blocked.rs']='file',['/work/m/src/secret.rs']='file',['/work/m/link']='link',['/work/m/Cargo.toml']='file',
  ['/work/m/src/fixture.rs']='file',['/work/m/src/empty.rs']='file',['/work/m/src/notes.md']='file',
  ['/work/m/src/many.rs']='file',['/work/m/src/bigline.rs']='file',['/work/m/src/esc']='link',
  ['/work/m2/secret.txt']='file'}
local f='src/a.rs'
local chat={adapter={name='glimmer'},bufnr=13}
local cli={id=1, root_dir=root,name='rust_analyzer',offset_encoding='utf-16',config={filetypes={'rust'}}}
local row={'fn word(x: i8) { words(word); }','fn words() {}','// æ word'}
local lua_row={'local M = {}','function M.record() end','local recorded = 1','local recorder = 2'}
local line=''
local events,commands={},{}
-- read_numbered fixtures. Disk rows differ from buffer rows so origin
-- preference is observable; buffer 5 is loaded (see nvim mocks below)
-- and nvim_buf_get_name maps it to root..'/'..f (src/a.rs).
local rn_disk, rn_buffer, rn_bufload_seen, rn_buf30_loaded, rn_buf30_changed, rn_disk_reads, rn_buffer_reads
local rn_fixture_disk = {
  'fn example() {', '    let value = 42;', '', '    println!("{}", value);', '}',
  '45 | pre-numbered', '# Heading', '```lua', '  local x = 1\t', 'trailing   ',
  'æ unicode', 'last',
}
local rn_fixture_buffer = { 'BUFFER-FIRST', '    buffer second  ', '   ', 'BUFFER-FOURTH', 'BUFFER-FIFTH' }
local rn_empty_disk = {}
local rn_notes_disk = { '# Title', '', '```rust', 'fn f() {}', '```', '1 | already numbered' }
local rn_many_disk = {}
for i = 1, 5000 do rn_many_disk[i] = string.format('line %d: %s', i, string.rep('x', 40)) end
local rn_bigline_disk = { 'ok one', string.rep('y', 14000), 'ok three' }
-- The module computes the trusted Lua tree from ~/.local/share/chezmoi;
-- the mock maps that expansion onto the /work/m root so local_path's
-- realpath identity check passes and containment is exercised as in
-- production (chat rooted at the parent chezmoi repository).
local lua_tree=root..'/dot_config/nvim'
local lua_file=lua_tree..'/lua/config/glimmer_stats.lua'
local sibling_tree=root..'/dot_config/nvim2'
local sibling_file=sibling_tree..'/lua/config/evil.lua'
local lua_loaded, lua_init, lua_all, lua_wd, lua_wait_fail, lua_syms, lua_symlink, lua_ls_client, stylua_client
local lua_init_clients, lua_bufloads, lua_request_calls
local real=function(p)
 if lua_symlink and p==lua_file then return lua_symlink end
 if p=='/home/jon/.local/share/chezmoi/dot_config/nvim' then return lua_tree end
 if files[p] or p=='/home/jon' or p==lua_tree or p==lua_file or p==sibling_tree or p==sibling_file then return p end end
local stat=function(p)
 if files[p] then return {type=files[p],size=12} end
 if p==root..'/src/many.rs' then return {type='file',size=300000} end
 if p==root..'/src/bigline.rs' then return {type='file',size=20000} end
 if p==lua_file or p==sibling_file then return {type='file',size=12} end
 -- Any proper ancestor of a Lua target is a directory.
 if lua_file:sub(1,#p+1)==p..'/' or sibling_file:sub(1,#p+1)==p..'/' then return {type='directory',size=12} end
end
local method, reply, args, report, request_calls
local uri='file:///work/m/src/a.rs'
local range={start={line=0,character=3}}
local function node(kind,first,last,name,children)
  return {type=function() return kind end,field=function()return {name} end, named=function()return true end,
  range=function() return first,0,last,10 end,iter_children=function()
   local i=0;return function()i=i+1;return (children or {})[i]end end}
end
local word=node('function_item',0,0,'word')
local tree=node('source_file',0,1,nil,{word,node('function_item',1,1,'words')})
vim={
 NIL={},
 wait=function(timeout, cond, interval)
  if lua_wait_fail then return false end
  if lua_wd then wd=lua_wd end
  return cond() end,
 fn={expand=function(s) return s=='~' and '/home/jon' or s:sub(1,2)=='~/' and '/home/jon/'..s:sub(3) or s end,getcwd=function()return wd end,
 readfile=function(path)
  if rn_disk_reads then rn_disk_reads[#rn_disk_reads+1]=path end
  if path==root..'/src/fixture.rs' then return rn_disk or rn_fixture_disk end
  if path==root..'/src/empty.rs' then return rn_empty_disk end
  if path==root..'/src/notes.md' then return rn_notes_disk end
  if path==root..'/src/many.rs' then return rn_many_disk end
  if path==root..'/src/bigline.rs' then return rn_bigline_disk end
  return path==lua_file and lua_row or row end,
 bufadd=function(path) return path==lua_file and 20 or 5 end,
 bufload=function() lua_bufloads=(lua_bufloads or 0)+1; lua_loaded=20; return true end},
 uv={fs_realpath=real,fs_stat=stat,fs_lstat=stat,cwd=function()return root end},
 bo={[13]={filetype='codecompanion',modifiable=true},[5]={buftype=''},[20]={filetype='lua',buftype=''},[21]={filetype='lua',buftype='',modified=true},[22]={filetype='lua',buftype=''},[30]=setmetatable({buftype=''},{__index=function(_,k) if k=='modified' then return rn_buf30_changed==true end end})},g={},log={levels={}},
 tbl_keys=function(t)local a={};for k in pairs(t)do table.insert(a,k)end;return a end,
 api={nvim_create_autocmd=function(n,o)events[o.pattern or 'ui']=o.callback end,
 nvim_create_user_command=function(n,fn)commands[n]=fn end, nvim_create_augroup=function() return 1 end,
 nvim_get_current_buf=function()return chat.open and 13 or 5 end, nvim_buf_line_count=function(b)return b==5 and 3 or 1 end,
 nvim_buf_set_lines=function(_,_,_,_,l)line=l[1]end,
 nvim_buf_get_lines=function(b)
  if b==5 then return row end
  if b==30 then
   if rn_buffer_reads then rn_buffer_reads[#rn_buffer_reads+1]='30' end
   return rn_buffer or {}
  end
  if b==20 or b==21 then return lua_row end
  return {line} end,
 nvim_win_set_cursor=function()end,
 nvim_list_bufs=function()
  local bufs={5}
  if lua_loaded then bufs[#bufs+1]=lua_loaded end
  if rn_buf30_loaded then bufs[#bufs+1]=30 end
  return bufs end,
 nvim_buf_is_loaded=function(b)
  if b==30 then return rn_buf30_loaded end
  if b==20 or b==21 or b==22 then return lua_loaded==b end return true end,
 nvim_buf_get_name=function(b)
  if b==30 then return root..'/src/fixture.rs' end
  return (b==20 or b==21 or b==22) and lua_file or root..'/'..f end,
 nvim_buf_get_offset=function()return 63 end},
 print=function(o)report=o end,
 schedule=function(cb)cb()end, defer_fn=function(cb)cb()end,
 fs={basename=function()return'm'end,dir=function(path)local t={};for k,v in pairs(files)do local n=k:match('^'..path..'/([^/]+)$');if n then t[n]=v end end;return pairs(t)end},
 -- Sorted-key single-line serializer standing in for vim.inspect.
 inspect=function(v)
  if type(v)~='table' then return type(v)=='string' and string.format('%q',v) or tostring(v) end
  local keys={}
  for k in pairs(v) do keys[#keys+1]=k end
  table.sort(keys,function(a,b) return tostring(a)<tostring(b) end)
  local parts={}
  for _,k in ipairs(keys) do parts[#parts+1]=tostring(k)..' = '..vim.inspect(v[k]) end
  return '{ '..table.concat(parts,', ')..' }' end,
 json={encode=function()return 'json' end,decode=function()return {workspace_members={'id1','id2'},packages={{id='id1',name='app',manifest_path=root..'/Cargo.toml'},{id='id2',name='outside',manifest_path='/private/other/Cargo.toml'}}}end},
 uri_from_fname=function(s)return 'file://'..s end,uri_to_fname=function(s)return s:sub(8)end,
 -- Count UTF-8 code points (utf8.len on Lua 5.4; byte walk on LuaJIT).
 str_utfindex=function(s,e,i) local sub=s:sub(1,i)
  if utf8 then return utf8.len(sub) end
  local n=0 for byte in sub:gmatch('.') do if byte:byte() % 192 < 128 then n=n+1 end end return n end,
 lsp={get_clients=function(filter)
  if lua_all then return lua_all end
  if filter and filter.bufnr and lua_init then return lua_init end
  return{cli}end,buf_is_attached=function()return true end,util={convert_input_to_markdown_lines=function(s)return{s.value}end}},
 treesitter={get_string_parser=function()return {parse=function()return{{root=function()return tree end}}end}end,
 get_node_text=function(n) return n==word and row[1] or n end},
 system=function(cmd,opts)assert(cmd[1]=='cargo' and cmd[6]=='--frozen' and cmd[8]==root..'/Cargo.toml' and opts.cwd==root);return{wait=function()return{code=0,stdout='{}'}end}end,
}
function cli:supports_method()return true end
function cli:request_sync(m,p)
 method,args=m,p
 request_calls=(request_calls or 0)+1
 if m=='textDocument/prepareCallHierarchy' then return{result={{uri=uri,range=range,selectionRange=range,name='word'}}} end
 if reply=='timeout' then return nil end
 if reply=='nilresult' then return {} end
 if reply=='cancelled' then return {err={code=-32802}} end
 if reply=='userdata' then return {result=io.stdout} end
 return {result=reply}
end
-- LuaLS / StyLua mock clients. lua_init drives the attach wait;
-- lua_all drives single-client selection (StyLua coexistence).
lua_ls_client={id=2, root_dir=lua_tree,name='lua_ls',offset_encoding='utf-16',initialized=true,config={filetypes={'lua'}}}
stylua_client={id=3, root_dir=lua_tree,name='stylua',offset_encoding='utf-16',initialized=true,config={filetypes={'lua'}}}
function lua_ls_client:supports_method(m) return m~=nil end
function stylua_client:supports_method(m) return m~=nil end
function lua_ls_client:request_sync(m,p) method,args=m,p; lua_request_calls=(lua_request_calls or 0)+1; return {result=lua_syms} end
lua_init_clients={lua_ls_client}
local lua_path=lua_tree:sub(#root+2)..'/lua/config/glimmer_stats.lua'
local lua_uri='file://'..lua_file
-- Prebuilt LuaLS symbol replies for the filter tests.
local lua_syms_all={{name='recorded',selectionRange={start={line=0,character=0}}},
 {name='recorder',selectionRange={start={line=0,character=0}}},
 {name='M.record',selectionRange={start={line=1,character=0}}},
 {name='M.other',selectionRange={start={line=1,character=0}}},
 {name='record',selectionRange={start={line=2,character=0}}}}
local lua_syms_many={}
for i=1,85 do lua_syms_many[i]={name='filler'..i,selectionRange={start={line=i,character=0}}} end
lua_syms_many[#lua_syms_many+1]={name='M.record',selectionRange={start={line=86,character=0}}}
local delivered
-- Mirrors Chat:add_tool_output(tool, opts) in the installed plugin; the
-- orchestrator discards output.success's return, so delivery is captured here.
function chat:add_tool_output(tool, opts) delivered = opts; return opts end
-- Mirrors Chat:add_callback(event, callback) in the installed plugin; the
-- CodeCompanionChatCreated handler now calls it unconditionally
-- (on_closed and on_completed), so record registrations instead of erroring.
local callbacks = {}
function chat:add_callback(event, cb) callbacks[event] = cb; return cb end
local deny=false
package.loaded['config.glimmer_tools']={approval_hook=function(n,orig)
 return function(tool,tools)assert(n=='read_file' and orig==true and tools.chat==chat)
 local p=tool.args.filepath
 if deny then error('policy mismatch') end
 return p:match('blocked')~=nil end end,instructions=function()return 'custom' end}
package.loaded.codecompanion={buf_get_chat=function()return chat end,chat=function(opts)assert(opts.params.adapter=='glimmer' and opts.approval_mode=='ask');chat.open=true;events.CodeCompanionChatCreated({data={bufnr=13}})end}
local count=0
local function test(b,msg)assert(b,'test '..(count+1)..' '..tostring(msg));count=count+1 end
-- The navigation module requires its parts (config.glimmer.nav_*) from
-- the same source lua/ tree (init.lua also needs trust). Neovim's own module loader needs the real
-- vim.api, which this mock replaces, so preload them by path.
local lua_root=nav_path:gsub('/config/glimmer_navigation%.lua$','')
for _,part in ipairs({'nav_access','nav_source','nav_structure','nav_lsp','trust'}) do
  package.preload['config.glimmer.'..part]=function() return dofile(lua_root..'/config/glimmer/'..part..'.lua') end
end
local nav_module=dofile(nav_path)
test(nav_module and type(nav_module.register)=='function' and type(nav_module.brief)=='function'
  and type(nav_module.bind)=='function' and type(nav_module.prefill)=='function'
  and type(nav_module.check)=='function' and type(nav_module.allowed_adapter)=='function'
  and type(nav_module.output_report)=='function', 'extracted module exports the public interface')
test(nav_module.allowed_adapter(chat)==true and nav_module.allowed_adapter({adapter={name='openai'}})==false
  and not nav_module.allowed_adapter(nil), 'allowed_adapter gates on the glimmer adapter')
package.loaded['config.glimmer_navigation']=nav_module
-- The spec requires config.glimmer (lua/config/glimmer/init.lua), which
-- in turn requires the mocked navigation and policy modules above.
local spec_path=(arg and arg[1]) or 'codecompanion.lua'
package.loaded['config.glimmer']=dofile((spec_path:gsub('plugins/codecompanion%.lua$','config/glimmer/init.lua')))
local spec=dofile(spec_path)
spec.init()
for _,key in ipairs(spec.keys) do if key[1]=='<leader>mg' then key[2]()end end
test(line=='@{navigate} ')
local opts=spec.opts.interactions.chat
package.loaded['codecompanion.config']=spec.opts
local t=opts.tools
test(#t.groups.navigate.tools==6 and t.groups.agent==nil)
test(#t.opts.default_tools==1 and t.opts.default_tools[1]=='agent')
test(t.opts.approval_mode=='auto' and t.delete_file.opts.protect)
test(t.cargo_workspace.opts.require_approval_before==true)
-- read_numbered asks exactly when the read_file policy would ask for the
-- same path (the mock policy asks for paths containing 'blocked'); the
-- policy is re-enforced inside source() on execution.
local rn_approval=t.read_numbered.opts.require_approval_before
test(type(rn_approval)=='function', 'read_numbered approval is decided per call')
test(rn_approval({args={path='src/a.rs',start_line=1,end_line=2}},{chat=chat})==false, 'trusted read_numbered needs no approval')
test(rn_approval({args={path='src/blocked.rs',start_line=1,end_line=2}},{chat=chat})==true, 'read_numbered asks when read_file would ask')
test(t.read_numbered.opts.protect==true)
-- grep_numbered shares the policy; the searched path defaults to the root.
local gn_approval=t.grep_numbered.opts.require_approval_before
test(type(gn_approval)=='function' and gn_approval({args={query='x'}},{chat=chat})==false
  and gn_approval({args={query='x',path='src'}},{chat=chat})==false
  and gn_approval({args={query='x',path='src/blocked.rs'}},{chat=chat})==true, 'grep_numbered asks exactly when read_file would ask for the searched path')
local gn_schema=t.grep_numbered.callback().schema['function']
test(gn_schema.parameters.required[1]=='query' and #gn_schema.parameters.required==1
  and gn_schema.parameters.additionalProperties==false and gn_schema.parameters.properties.regex.type=='boolean', 'grep_numbered schema')
-- require_cmd_approval tools need a command string, or CodeCompanion's
-- "always accept" stores a boolean its per-command lookup cannot index.
for _, nav_name in ipairs(t.groups.navigate.tools) do
  local cs=t[nav_name].callback().output.cmd_string
  local a1=type(cs)=='function' and cs({args={path='src/a.rs',start_line=1,end_line=2}})
  local a2=type(cs)=='function' and cs({args={path='src/a.rs',start_line=1,end_line=3}})
  test(t[nav_name].opts.require_cmd_approval==true and type(a1)=='string' and a1:find(nav_name,1,true)==1
    and a1:find('src/a.rs',1,true) and a1~=a2 and not a1:find('\n',1,true), nav_name..' scopes session approvals to exact arguments')
end
local rn_schema=t.read_numbered.callback().schema['function']
test(rn_schema.name=='read_numbered' and rn_schema.parameters.additionalProperties==false
  and rn_schema.parameters.required[1]=='path' and rn_schema.parameters.required[2]=='start_line'
  and rn_schema.parameters.required[3]=='end_line'
  and rn_schema.parameters.properties.start_line.type=='integer'
  and rn_schema.parameters.properties.end_line.type=='integer'
  and rn_schema.description:find('1-based',1,true) and rn_schema.description:find('inclusive',1,true)
  and rn_schema.parameters.properties.start_line.description:find('inclusive',1,true), 'read_numbered schema documents 1-based inclusive ranges')
test(t.code_nav.opts.require_approval_before({args={action='hover'}}))
test(not t.code_nav.opts.require_approval_before({args={action='implementation'}}))
test(opts.opts.system_prompt({adapter={name='openai'}, default_system_prompt='base'})=='base')
test(opts.opts.system_prompt({adapter=chat.adapter,default_system_prompt='base'}):find('custom'))
local function run(n,a)
 local tool=t[n].callback()
 tool.args=a
 local meta={tools={chat=chat}}
 tool.handlers.setup(tool,meta)
 local r=tool.cmds[1](tool,a)
 if r.status~='success' then error(n..' failed '..r.data) end
 delivered=nil
 tool.output.success(tool,{r.data},meta)
 assert(delivered and type(delivered.content)=='string', n..' delivered no content')
 return delivered.content
end
local function has(s,t) test(s:find(t,1,true),s..' lacks '..t)end
local function nav(a) a.path=a.path or f;return run('code_nav',a)end
has(run('project_map',{path='.'}),'src/')
local listing=run('project_map',{path='src'})
has(listing,'a.rs')
test(not listing:find('secret') and not listing:find('blocked'))
for _,p in ipairs({'../a.rs','/etc/passwd','src/../a.rs','link/a.rs','.env','src/secret.rs','src/blocked.rs','./src/a.rs','src//a.rs'})do
 has(nav{action='workspace',symbol='word',path=p},'refused')
end
deny=true;has(nav{action='workspace'},'refused');deny=false
wd='/home/jon';has(run('project_map',{path='.'}),'new Glimmer');wd=root
chat.adapter.name='openai';has(run('project_map',{path='.'}),'restricted');chat.adapter.name='glimmer'
local s=run('rust_structure',{path=f,symbol='word',body=true})
has(s,'fn word(');test(not s:find('fn words'))
has(run('rust_structure',{path=f}),'2-2 function_item words')
has(run('cargo_workspace',{path='Cargo.toml'}),'members=2, visible=1')
has(run('cargo_workspace',{path='../Cargo.toml'}),'Expected')
has(nav{action='references',symbol='word',line=1},'Ambiguous')
has(nav{action='definition',symbol='word',line=2},'No exact')
reply={{uri=uri,range=range},{uri='file:///outside.rs',range=range},{uri='file:///work/m/src/secret.rs',range=range}}
s=nav{action='references',line=1,symbol='word',occurrence=2}
has(s,'src/a.rs:1');test(not s:find('secret') and not s:find('outside'));test(args.context.includeDeclaration)
reply={targetUri=uri,targetSelectionRange=range}
for _,op in ipairs({'implementation','definition','type_definition'})do
 has(nav{action=op,line=3,symbol='word'},'src/a.rs:1');test(args.position.character==5)
end
reply={{name='word',location={uri=uri,range=range}},{name='words',location={uri=uri,range=range}}}
s=nav{action='workspace',symbol='word'}
has(s,'src/a.rs:1 word');test(not s:find('words'))
reply={{name='word',selectionRange=range}}
has(nav{action='document_symbols'},'src/a.rs:1 word')
reply={{from={uri=uri,range=range,name='caller'},to={uri=uri,range=range,name='callee'}}}
has(nav{action='incoming',line=3,symbol='word'},'caller');test(method=='callHierarchy/incomingCalls')
has(nav{action='outgoing',line=3,symbol='word'},'callee');test(method=='callHierarchy/outgoingCalls')
reply={contents={value='doc'}};has(nav{action='hover',line=3,symbol='word'},'doc')
reply='timeout';has(nav{action='document_symbols'},'timed out')
-- reliability: server-empty (null) is a valid empty answer, not an error
reply=vim.NIL;has(nav{action='definition',line=3,symbol='word'},'No LSP result')
-- reliability: an empty result table is also a server-empty answer
reply={};has(nav{action='definition',line=3,symbol='word'},'No LSP result')
-- reliability: an error-free reply with result=nil is a server-empty
-- answer, not an unexpected result or a timeout
reply='nilresult';has(nav{action='definition',line=3,symbol='word'},'No LSP result')
-- reliability: unrelated userdata is not vim.NIL and must fail safely
test(io.stdout ~= vim.NIL, 'mock userdata differs from vim.NIL')
reply='userdata';has(nav{action='definition',line=3,symbol='word'},'Unexpected LSP result')
-- reliability: -32802 is ServerCancelled and must not be retried
request_calls=0;reply='cancelled'
has(nav{action='definition',line=3,symbol='word'},'LSP request failed');test(request_calls==1,'ServerCancelled not retried')
reply={{name='word',selectionRange=range}}
commands.GlimmerNavCheck({args=f});test(report.checks.policy_read=='PASS' and report.client=='rust_analyzer')
local keys={}
for _,binding in ipairs(spec.keys)do keys[binding[1]]=binding[2] end
test(keys['<leader>mc']=='<cmd>CodeCompanionChat adapter=claude_code<cr>')
test(keys['<leader>mo']=='<cmd>CodeCompanionChat adapter=ollama model=qwen3-coder:30b-48k<cr>')
test(keys['<leader>mN']=='<cmd>CodeCompanionChat<cr>')
test(spec.opts.opts.log_level=='WARN')
test(type(t.read_file.opts.require_approval_before)=='function')
test(type(t.run_command.opts.require_approval_before)=='function')
for k,v in pairs(report.checks)do test(v=='PASS',k) end
-- GlimmerOutputCheck must reach the module's output_report (regression: the
-- extraction moved allowed_adapter/output_report but the command still
-- referenced them as plugin-file locals).
commands.GlimmerOutputCheck({args=''});test(report.api=='table' and report.tool_messages==0)
chat.adapter.name='openai';local before=report;commands.GlimmerOutputCheck({args=''})
test(report==before, 'GlimmerOutputCheck refuses non-Glimmer chats')
chat.adapter.name='glimmer'
test(nav_module.brief():find('use project_map',1,true)~=nil, 'brief still generates navigation guidance')
-- Lua Phase 1: unopened trusted Lua file auto-attaches and selects LuaLS
-- (not StyLua); filtering is applied before the 80-result allowance.
lua_init=lua_init_clients; lua_all={lua_ls_client,stylua_client}; lua_loaded=nil; lua_syms=lua_syms_all
s=nav{action='document_symbols',path=lua_path}
has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:1'); test(not s:find('src/a.rs'))
lua_syms=lua_syms_many
s=nav{action='document_symbols',path=lua_path,symbol='M.record'};has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:87');test(not s:find('filler'))
s=nav{action='document_symbols',path=lua_path,symbol='record'};has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:87');test(not s:find('filler'))
lua_syms=lua_syms_all
s=nav{action='document_symbols',path=lua_path,symbol='record'}
has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:3');has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:2')
test(not s:find('recorded') and not s:find('recorder') and not s:find('M.other'))
-- Already-loaded (unsaved) buffer: reused, not reloaded (no bufload).
lua_loaded=21
s=nav{action='document_symbols',path=lua_path};has(s,'dot_config/nvim/lua/config/glimmer_stats.lua:1')
-- Untrusted / refused paths never auto-attach and never load a buffer.
lua_loaded=nil; lua_bufloads=0; lua_request_calls=0
has(nav{action='document_symbols',path='dot_config/nvim2/lua/config/evil.lua'},'trusted Lua')
test(lua_bufloads==0 and lua_request_calls==0, 'sibling prefix loads nothing')
lua_loaded=nil;lua_symlink='/etc/passwd'
-- Symlink escape: local_path rejects before any buffer load.
has(nav{action='document_symbols',path=lua_path},'refused')
test(lua_bufloads==0 and lua_request_calls==0, 'symlink escape loads nothing');lua_symlink=nil
-- Initialization timeout is bounded and reported, with no LSP dispatch.
lua_init=nil; lua_all=nil; lua_bufloads=0; lua_request_calls=0; lua_wait_fail=true
has(nav{action='document_symbols',path=lua_path},'lua_ls attached')
test(lua_request_calls==0, 'timeout dispatches no LSP request')
lua_wait_fail=false;lua_init=lua_init_clients;lua_all={lua_ls_client,stylua_client}
-- Project change during the initialization wait is rejected and no LSP
-- request is dispatched against the changed project.
lua_init=nil; lua_all=nil; lua_bufloads=0; lua_request_calls=0; lua_wd='/home/jon'
has(nav{action='document_symbols',path=lua_path},'Chat or project changed')
test(lua_request_calls==0, 'project change dispatches no LSP request')
lua_wd=nil; wd=root; lua_init=lua_init_clients; lua_all={lua_ls_client,stylua_client}
-- GlimmerNavCheck is language-aware for Lua and passes without Rust checks.
lua_init=lua_init_clients; lua_all={lua_ls_client,stylua_client}; lua_loaded=nil; lua_syms=lua_syms_all
commands.GlimmerNavCheck({args=lua_path})
test(report.language=='lua' and report.client=='lua_ls' and report.checks.lua_ls_attached=='PASS'
 and report.checks.lua_document_symbols=='PASS' and report.checks.lsp_symbols=='PASS'
 and report.checks.rust_items==nil, 'Lua check is language-aware')
lua_init=nil; lua_all=nil; lua_loaded=nil
test(nav_module.brief():find('use project_map',1,true)~=nil, 'brief still generates navigation guidance')
-- brief() carries the permanent Lua investigation guidance (LUA-GUIDANCE-829417).
local brief=nav_module.brief()
test(brief:find('document_symbols with a symbol filter',1,true)~=nil
  and brief:find('M.record',1,true)~=nil and brief:find('lua_ls attaches on demand',1,true)~=nil
  and brief:find('Empty LuaLS results do not prove absence',1,true)~=nil
  and brief:find('avoid run_command for routine source discovery',1,true)~=nil, 'brief includes Lua navigation guidance')
test(brief:find('prefer grep_numbered',1,true)~=nil, 'brief recommends grep_numbered')
test(brief:find('prefer read_numbered',1,true)~=nil and brief:find('1-based',1,true)~=nil
  and brief:find('not part of the source text',1,true)~=nil and brief:find('never copy them into edits',1,true)~=nil
  and brief:find('Never estimate exact source locations',1,true)~=nil, 'brief includes read_numbered guidance')
-- ----------------------------------------------------------------------
-- read_numbered (NUMBERED-READ-829461)
-- ----------------------------------------------------------------------
local function rn(a)
  return run('read_numbered', a)
end
local function rn_raw(n, a)
  local tool=t[n].callback()
  tool.args=a
  local meta={tools={chat=chat}}
  tool.handlers.setup(tool, meta)
  local r=tool.cmds[1](tool, a)
  assert(r.status=='success', n..' failed '..tostring(r.data))
  return r.data
end
local function rn_split(s)
  local out={}
  for line in (s..'\n'):gmatch('(.-)\n') do out[#out+1]=line end
  return out
end
-- Disk fallback, first line, nonzero offset, inclusive end, blank lines,
-- indentation, trailing whitespace, pre-numbered lines, total count.
rn_bufload_seen=nil; rn_buffer=nil; rn_disk=nil; rn_disk_reads={}; rn_buffer_reads={}
local s=rn({path='src/fixture.rs', start_line=1, end_line=4})
local ls=rn_split(s)
test(ls[1]=='Source: src/fixture.rs' and ls[2]=='Lines 1-4 of 12 (1-based)'
  and ls[3]=='Origin: disk file', 'read_numbered header reports source, range, total, disk origin')
test(ls[5]=='1 | fn example() {' and ls[6]=='2 |     let value = 42;'
  and ls[7]=='3 | ' and ls[8]=='4 |     println!("{}", value);', '1-based first-line read preserves indentation and blank lines')
test(#rn_disk_reads==1 and rn_disk_reads[1]==root..'/src/fixture.rs', 'disk fallback reads the approved disk source once')
test(rn_buffer_reads==nil or #rn_buffer_reads==0, 'disk fallback does not consult the loaded buffer')
s=rn({path='src/fixture.rs', start_line=6, end_line=8})
ls=rn_split(s)
test(ls[2]=='Lines 6-8 of 12 (1-based)' and ls[5]=='6 | 45 | pre-numbered'
  and ls[6]=='7 | # Heading' and ls[7]=='8 | ```lua', 'nonzero offset, inclusive end, pre-numbered lines and Markdown preserved')
s=rn({path='src/fixture.rs', start_line=9, end_line=12})
ls=rn_split(s)
test(ls[5]=='9 |   local x = 1\t' and ls[6]=='10 | trailing   ' and ls[7]=='11 | æ unicode'
  and ls[8]=='12 | last' and ls[2]=='Lines 9-12 of 12 (1-based)', 'tabs, trailing whitespace and unicode preserved')
s=rn({path='src/notes.md', start_line=1, end_line=6})
ls=rn_split(s)
test(ls[2]=='Lines 1-6 of 6 (1-based)' and ls[5]=='1 | # Title' and ls[6]=='2 | '
  and ls[7]=='3 | ```rust' and ls[8]=='4 | fn f() {}' and ls[9]=='5 | ```'
  and ls[10]=='6 | 1 | already numbered', 'Markdown headings and code fences preserved verbatim')
-- Unsaved-buffer preference and origin reporting.
rn_buf30_loaded=true; rn_buf30_changed=true; rn_buffer=rn_fixture_buffer; rn_disk_reads={}; rn_buffer_reads={}
s=rn({path='src/fixture.rs', start_line=1, end_line=3})
ls=rn_split(s)
test(ls[2]=='Lines 1-3 of 5 (1-based)' and ls[3]=='Origin: modified Neovim buffer'
  and ls[5]=='1 | BUFFER-FIRST' and ls[6]=='2 |     buffer second  '
  and ls[7]=='3 |    ', 'loaded buffer (unsaved changes) preferred over disk, origin reported')
test(#rn_buffer_reads==1 and rn_buffer_reads[1]=='30' and #rn_disk_reads==0, 'buffer preference never reads disk')
-- Unchanged loaded buffer: same preference, distinct origin label.
rn_buf30_changed=false; rn_disk_reads={}; rn_buffer_reads={}
s=rn({path='src/fixture.rs', start_line=1, end_line=2})
ls=rn_split(s)
test(ls[3]=='Origin: Neovim buffer' and ls[5]=='1 | BUFFER-FIRST'
  and #rn_buffer_reads==1 and #rn_disk_reads==0, 'unchanged loaded buffer reports Neovim buffer, not modified')
rn_buf30_loaded=nil; rn_buf30_changed=nil; rn_buffer=nil
-- EOF clamping and start beyond EOF.
s=rn({path='src/fixture.rs', start_line=11, end_line=999})
ls=rn_split(s)
test(ls[2]=='Lines 11-12 of 12 (1-based)' and ls[5]=='11 | æ unicode' and ls[6]=='12 | last'
  and ls[7]==nil, 'end_line beyond EOF is clamped and the actual range reported')
s=rn({path='src/fixture.rs', start_line=99, end_line=100})
ls=rn_split(s)
test(ls[2]=='Lines: none of 12 (1-based)' and s:find('start_line 99 is beyond EOF. Last line is 12.',1,true)
  and not s:find('99-100',1,true) and not s:find(' | ',1,true), 'start beyond EOF is explicit, claims no range and returns no source')
-- Empty file.
s=rn({path='src/empty.rs', start_line=1, end_line=5})
ls=rn_split(s)
test(ls[2]=='Lines: none of 0 (1-based)' and s:find('the file is empty',1,true)
  and not s:find('1-5',1,true), 'empty file reported explicitly without a claimed range')
-- Invalid ranges: rejected without any source access.
for _, bad in ipairs({
  {start_line=0, end_line=1}, {start_line=1, end_line=0}, {start_line=-1, end_line=2},
  {start_line=1.5, end_line=2}, {start_line=1, end_line=2.5}, {start_line=3, end_line=2},
  {start_line='1', end_line=2}, {start_line=1}, {end_line=2},
}) do
  rn_disk_reads={}; rn_buffer_reads={}
  local out=rn_raw('read_numbered', {path='src/fixture.rs', start_line=bad.start_line, end_line=bad.end_line})
  test(out:find('Invalid range',1,true)~=nil, 'invalid range rejected (start='..tostring(bad.start_line)..', end='..tostring(bad.end_line)..')')
  test(#rn_disk_reads==0 and (rn_buffer_reads==nil or #rn_buffer_reads==0), 'invalid range reads no source')
end
-- Output truncation: complete lines only, actual range and next unread line.
rn_disk_reads={}
s=rn({path='src/many.rs', start_line=1, end_line=5000})
test(#s<=13500, 'truncation stays within the navigation output budget')
ls=rn_split(s)
local last_line=ls[#ls-1]
local returned_last=tonumber((last_line:match('^(%d+) | line (%d+):') or ''):match('^(%d+)'))
test(last_line:match('^%d+ | line %d+:')~=nil and returned_last~=nil and returned_last<5000
  and ls[#ls]:find('next unread line is '..(returned_last+1),1,true)~=nil, 'truncation stops at a complete line and reports continuation')
test(ls[2]:find('Lines 1-'..returned_last..' of 5000 (1-based)',1,true)~=nil, 'truncated header reports the actual returned range')
test(not s:find('\nline %d+:') and not s:find('%[%d+ | line %d+: x'), 'no partial source line in truncated output')
-- Following continuation notices covers every line exactly once and terminates.
local covered, next_start, calls, chain_ok = 0, 1, 0, true
while next_start and calls < 100 do
  calls=calls+1
  local chunk=rn({path='src/many.rs', start_line=next_start, end_line=5000})
  chain_ok=chain_ok and #chunk<=13500
  for n, idx in chunk:gmatch('\n(%d+) | line (%d+):') do
    chain_ok=chain_ok and tonumber(n)==covered+1 and tonumber(idx)==covered+1
    covered=covered+1
  end
  next_start=tonumber(chunk:match('next unread line is (%d+)%]$'))
end
test(chain_ok and covered==5000 and next_start==nil and calls>1 and calls<100,
  'continuation chunks stay within budget and reach EOF contiguously without repeating lines')
-- Oversized individual lines: no content leak, no loop, explicit notice.
s=rn({path='src/bigline.rs', start_line=1, end_line=3})
ls=rn_split(s)
test(ls[2]=='Lines 1-3 of 3 (1-based)' and ls[5]=='1 | ok one' and ls[6]=='2 | [line 2 not displayed: too large (14000 bytes)]'
  and ls[7]=='3 | ok three' and ls[8]==nil and not s:find('yyy',1,true), 'oversized middle line is reported without partial content')
s=rn({path='src/bigline.rs', start_line=2, end_line=3})
ls=rn_split(s)
test(ls[2]=='Lines 2-3 of 3 (1-based)' and ls[5]=='2 | [line 2 not displayed: too large (14000 bytes)]'
  and ls[6]=='3 | ok three' and ls[7]==nil and not s:find('yyy',1,true)
  and not s:find('next unread line is 2',1,true), 'oversized first line is reported, consumed and cannot loop')
s=rn({path='src/bigline.rs', start_line=2, end_line=2})
test(rn_split(s)[2]=='Lines 2-2 of 3 (1-based)' and not s:find('truncated',1,true), 'oversized single-line request completes')
-- NUL bytes (newlines in Neovim line lists) never create unnumbered output lines.
rn_disk={'before', 'a\nb', 'after'}
s=rn({path='src/fixture.rs', start_line=1, end_line=3})
ls=rn_split(s)
test(ls[5]=='1 | before' and ls[6]=='2 | [line 2 not displayed: contains NUL bytes (3 bytes)]'
  and ls[7]=='3 | after' and ls[8]==nil, 'NUL-containing line reported without breaking numbering')
rn_disk=nil
-- Authorization: refused paths never read source. Reset read tracking
-- before each case so absence is proven, not just the error message.
local function rn_refused(path, why)
  rn_disk_reads={}; rn_buffer_reads={}
  local out=rn({path=path, start_line=1, end_line=1})
  test(out:find(why,1,true)~=nil, 'read_numbered refuses '..path)
  test(#rn_disk_reads==0 and (rn_buffer_reads==nil or #rn_buffer_reads==0), 'refused path reads no source: '..path)
end
rn_buf30_loaded=nil
rn_refused('../a.rs', 'refused')
rn_refused('/etc/passwd', 'refused')
rn_refused('src/../a.rs', 'refused')
rn_refused('link/a.rs', 'refused')
rn_refused('.env', 'refused')
rn_refused('src/secret.rs', 'refused')
rn_refused('src/blocked.rs', 'refused')
rn_refused('./src/a.rs', 'refused')
rn_refused('src//a.rs', 'refused')
rn_refused('src/esc/x.rs', 'refused')
rn_refused('../m2/secret.txt', 'refused')
deny=true
rn_disk_reads={}; rn_buffer_reads={}
local denied=rn({path='src/a.rs', start_line=1, end_line=1})
test(denied:find('refused',1,true)~=nil and #rn_disk_reads==0
  and (rn_buffer_reads==nil or #rn_buffer_reads==0), 'policy denial refuses without reading')
deny=false
-- Non-Glimmer execution refusal and project-change rejection.
chat.adapter.name='openai'
test(rn_raw('read_numbered', {path='src/fixture.rs', start_line=1, end_line=1}):find('restricted',1,true)~=nil, 'non-Glimmer read_numbered refused')
chat.adapter.name='glimmer'
wd='/home/jon'
test(rn_raw('read_numbered', {path='src/fixture.rs', start_line=1, end_line=1}):find('new Glimmer',1,true)~=nil, 'read_numbered requires the bound project root')
wd=root
-- Example output from a regression fixture, delivered through the
-- tool output path (run() asserts delivery and returns the content).
rn_buf30_loaded=nil; rn_buffer=nil
local example=rn({path='src/fixture.rs', start_line=1, end_line=5})
test(example:find('Source: src/fixture.rs',1,true) and example:find('Lines 1-5 of 12 (1-based)',1,true)
  and example:find('1 | fn example() {',1,true) and example:find('2 |     let value = 42;',1,true)
  and example:find('3 | ',1,true) and example:find('4 |     println!("{}", value);',1,true)
  and example:find('5 | }',1,true), 'delivered example output matches the numbered fixture')
print(count..' assertions passed with mocked Neovim, LSP, Cargo, Tree-sitter, policy and v19 tool callbacks.')
