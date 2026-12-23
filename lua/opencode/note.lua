local config = require('opencode.config')
local messaging = require('opencode.services.messaging')
local program_status = require('opencode.services.program_status')
local Promise = require('opencode.promise')
local session_runtime = require('opencode.services.session_runtime')
local util = require('opencode.util')

local M = {}

---@class OpencodeNoteTarget
---@field key string
---@field directory string

---@class OpencodeNotePrompt: OpencodeNoteTarget
---@field prompt string

---@class OpencodeNoteWait
---@field input_id? string
---@field stop_pulse? fun()

---@class OpencodeNoteBinding
---@field session? OpencodeSession
---@field observation? OpencodeObservation
---@field opening? Promise<OpencodeNoteSession>
---@field running? OpencodeObservation
---@field interrupting? Promise<boolean>
---@field unsubscribe? fun()
---@field buf? integer
---@field label string
---@field reply string
---@field blocked? string
---@field pending? boolean
---@field prompts integer
---@field waiting OpencodeNoteWait[]

---@type table<string, table<string, OpencodeNoteBinding>>
local bindings = {}

---@type table<integer, {win: integer, buf: integer}>
local panes = {}

local gutter = vim.api.nvim_create_namespace('opencode.note.gutter')

---@param buf integer
---@param row integer
---@return fun()
local function pulse_gutter(buf, row)
  local api = vim.api
  local sign = { sign_text = '⋮', sign_hl_group = 'Comment' }
  ---@type integer?
  local mark = api.nvim_buf_set_extmark(buf, gutter, row, 0, sign)

  local function pulse()
    if not mark or not api.nvim_buf_is_loaded(buf) then
      return
    end
    local position = api.nvim_buf_get_extmark_by_id(buf, gutter, mark, {})
    if #position == 0 then
      return
    end
    sign.id = mark
    sign.sign_hl_group = sign.sign_hl_group == 'Comment' and 'Normal' or 'Comment'
    api.nvim_buf_set_extmark(buf, gutter, position[1], position[2], sign)
    vim.defer_fn(pulse, 700)
  end

  vim.defer_fn(pulse, 700)
  return function()
    if mark and api.nvim_buf_is_valid(buf) then
      api.nvim_buf_del_extmark(buf, gutter, mark)
    end
    mark = nil
  end
end

---@param binding OpencodeNoteBinding
---@param wait OpencodeNoteWait
local function stop_waiting(binding, wait)
  wait.input_id = nil
  if wait.stop_pulse then
    wait.stop_pulse()
    wait.stop_pulse = nil
  end
  for index, entry in ipairs(binding.waiting) do
    if entry == wait then
      table.remove(binding.waiting, index)
      break
    end
  end
end

---@param opts OpencodeNoteTarget
---@return string
local function target_directory(opts)
  assert(opts.key ~= '', 'OpenCode note key cannot be empty')
  assert(opts.directory ~= '', 'OpenCode note directory cannot be empty')
  return vim.fs.normalize(vim.fn.fnamemodify(opts.directory, ':p'))
end

---@param opts OpencodeNoteTarget
---@return OpencodeNoteBinding, string
local function binding_for(opts)
  local directory = target_directory(opts)
  local notes = bindings[directory]
  if not notes then
    notes = {}
    bindings[directory] = notes
  end
  local binding = notes[opts.key]
  if not binding then
    binding = { label = vim.fs.basename(opts.key), reply = '', prompts = 0, waiting = {} }
    notes[opts.key] = binding
  end
  return binding, directory
end

---@param buf integer
---@param reply string
local function write_reply(buf, reply)
  local windows = vim.fn.win_findbuf(buf)
  local last = vim.api.nvim_buf_line_count(buf)
  local following = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_cursor(win)[1] == last
  end, windows)
  local lines = vim.split(reply, '\n', { plain = true })
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, win in ipairs(following) do
    vim.api.nvim_win_set_cursor(win, { #lines, 0 })
  end
end

---@param observation OpencodeObservation
---@param binding OpencodeNoteBinding
local function update_reply(observation, binding)
  local state = observation:read()
  if state.sync.messages.state ~= 'current' then
    return
  end
  local waiting = {}
  for _, wait in ipairs(binding.waiting) do
    if wait.input_id then
      waiting[wait.input_id] = wait
    end
  end
  local seen = {}
  local messages = {}
  for _, id in ipairs(state.entry_order) do
    if waiting[id] and waiting[id].input_id then
      seen[#seen + 1] = waiting[id]
    end
    local entry = state.entries_by_id[id]
    if entry and entry.kind == 'assistant' then
      local text = {}
      for _, part in ipairs(entry.content) do
        if part.kind == 'text' then
          text[#text + 1] = part.text
        end
      end
      local reply = table.concat(text)
      if reply ~= '' then
        messages[#messages + 1] = reply
        if reply:match('%S') and #seen > 0 then
          stop_waiting(binding, table.remove(seen, 1))
        end
      end
    end
  end
  local reply = table.concat(messages, '\n\n')
  if reply ~= binding.reply then
    binding.reply = reply
    if binding.buf and vim.api.nvim_buf_is_valid(binding.buf) then
      write_reply(binding.buf, reply)
    end
  end
end

---@param binding OpencodeNoteBinding
---@return integer
local function output_buffer(binding)
  if binding.buf and vim.api.nvim_buf_is_valid(binding.buf) then
    return binding.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  binding.buf = buf
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].filetype = 'markdown'
  write_reply(buf, binding.reply)
  return buf
end

---@param binding OpencodeNoteBinding
---@param toggle boolean
---@return boolean visible
local function show(binding, toggle)
  local tab = vim.api.nvim_get_current_tabpage()
  local buf = output_buffer(binding)
  local pane = panes[tab]
  if pane and vim.api.nvim_win_is_valid(pane.win) and vim.api.nvim_win_get_buf(pane.win) == pane.buf then
    if pane.buf == buf then
      if toggle then
        vim.api.nvim_win_close(pane.win, false)
        panes[tab] = nil
        return false
      end
      return true
    end
    vim.api.nvim_win_set_buf(pane.win, buf)
    pane.buf = buf
  else
    local win = vim.api.nvim_open_win(buf, false, { split = 'right', win = -1 })
    pane = { win = win, buf = buf }
    panes[tab] = pane
  end
  vim.wo[pane.win].winbar = 'OpenCode Note'
  vim.api.nvim_win_set_cursor(pane.win, { vim.api.nvim_buf_line_count(buf), 0 })
  return true
end

---Toggle the reply split in the current Neovim tab, without starting a session.
---@param opts OpencodeNoteTarget
---@return boolean visible
function M.toggle(opts)
  local binding = binding_for(opts)
  return show(binding, true)
end

---Show the note's reply split without taking focus or starting a session.
---@param opts OpencodeNoteTarget
function M.show(opts)
  local binding = binding_for(opts)
  show(binding, false)
end

---Return the session bound to the note without opening it.
---@param opts OpencodeNoteTarget
---@return OpencodeSession?
function M.session(opts)
  local notes = bindings[target_directory(opts)]
  local binding = notes and notes[opts.key]
  local session = binding and binding.session
  return session and vim.deepcopy(session)
end

---@param observation OpencodeObservation
---@param binding OpencodeNoteBinding
local function report_blocker(observation, binding)
  local previous = binding.blocked
  local blocked = program_status.blocked_kind(observation:read())
  binding.blocked = blocked
  if blocked and blocked ~= previous then
    local action = blocked == 'permission' and 'waiting for permission' or 'waiting for a question to be answered'
    vim.notify(('OpenCode note (%s): %s'):format(binding.label, action), vim.log.levels.WARN)
  end
end

---@param binding OpencodeNoteBinding
---@param directory string
---@param session? OpencodeSession
---@return OpencodeNoteSession
local function observe(binding, directory, session)
  local opened = session_runtime.open_note_session(directory, session):await()
  binding.session = opened.session
  if opened.observation ~= binding.observation then
    if binding.unsubscribe then
      binding.unsubscribe()
    end
    binding.blocked = nil
    binding.reply = ''
    if binding.buf and vim.api.nvim_buf_is_valid(binding.buf) then
      write_reply(binding.buf, binding.reply)
    end
    binding.unsubscribe = opened.observation:watch(
      { 'session', 'messages', 'inbox', 'permissions', 'questions' },
      function(observation, resource)
        if resource == 'messages' then
          update_reply(observation, binding)
        elseif resource == 'session' then
          local current = observation:read().session
          if current then
            binding.session = vim.deepcopy(current)
          end
          pcall(vim.cmd, 'redrawstatus')
        elseif resource == 'permissions' or resource == 'questions' then
          report_blocker(observation, binding)
        end
      end
    )
    binding.observation = opened.observation
    update_reply(opened.observation, binding)
    report_blocker(opened.observation, binding)
  end
  return opened
end

---@param binding OpencodeNoteBinding
---@param directory string
---@param session? OpencodeSession
---@return OpencodeNoteSession
local function opened_session(binding, directory, session)
  if binding.opening then
    return binding.opening:await()
  end
  local opening = Promise.async(function()
    return observe(binding, directory, session)
  end)()
  binding.opening = opening
  local ok, opened = pcall(function()
    return opening:await()
  end)
  if binding.opening == opening then
    binding.opening = nil
  end
  if not ok then
    error(opened, 0)
  end
  return opened
end

---Resolve and adopt an existing session without sending a prompt or opening a split.
---A local prompt and a session change cannot overlap on the same note.
---@type fun(opts: OpencodeNoteTarget, choose: fun(): OpencodeSession): Promise<OpencodeSession>
M.select = Promise.async(
  ---@return OpencodeSession
  function(opts, choose)
    local binding, directory = binding_for(opts)
    assert(not binding.pending and not binding.interrupting and binding.prompts == 0, 'This OpenCode note is busy')
    binding.pending = true
    local ok, opened = pcall(function()
      return observe(binding, directory, choose())
    end)
    binding.pending = false
    if not ok then
      error(opened, 0)
    end
    return opened.session
  end
)

---@type fun(opts: OpencodeNotePrompt): Promise<OpencodeSubmissionCompletion>
local submit = Promise.async(
  ---@return OpencodeSubmissionCompletion
  function(opts)
    local prompt = opts.prompt
    assert(prompt:match('%S'), 'OpenCode note prompt cannot be empty')
    local allowed, reason = util.check_prompt_allowed(config.prompt_guard, {})
    assert(allowed, reason or 'Prompt denied by prompt_guard')
    local binding, directory = binding_for(opts)
    assert(not binding.pending and not binding.interrupting, 'This OpenCode note already has a prompt in progress')
    local buf = vim.api.nvim_get_current_buf()
    local row = assert(vim.api.nvim_win_get_cursor(0)[1]) - 1
    show(binding, false)
    local wait = { stop_pulse = pulse_gutter(buf, row) }
    binding.waiting[#binding.waiting + 1] = wait
    binding.prompts = binding.prompts + 1
    local ok, completion = pcall(function()
      local opened = opened_session(binding, directory, binding.session)
      binding.running = opened.observation
      for _ = 1, 150 do
        local sync = opened.observation:read().sync.inbox
        if sync == nil or sync.state == 'current' or sync.state == 'error' or sync.state == 'unsupported' then
          break
        end
        Promise.delay(10):await()
      end
      return messaging
        .send_note_prompt(opened, prompt, function(id)
          wait.input_id = id
        end)
        :await()
    end)
    stop_waiting(binding, wait)
    binding.prompts = binding.prompts - 1
    if binding.prompts == 0 then
      binding.running = nil
    end
    if not ok then
      error(completion, 0)
    end
    ---@cast completion OpencodeSubmissionCompletion
    return completion
  end
)

local function notify_failure(err)
  vim.notify('OpenCode note: ' .. (type(err) == 'string' and err or vim.inspect(err)), vim.log.levels.ERROR)
end

---Send literal text to the note's session, opening its reply split without taking focus.
---Several prompts can be in flight on the same note; OpenCode queues them. The Promise
---rejects on invalid input or failure.
---@param opts OpencodeNotePrompt
---@return Promise<OpencodeSubmissionCompletion>
function M.send(opts)
  local result = submit(opts)
  result:catch(notify_failure)
  return result
end

---Interrupt the exact session used by an in-flight note prompt.
---Resolves to false if there is no such run to interrupt. Does not open a split.
---@param opts OpencodeNoteTarget
---@return Promise<boolean>
function M.cancel(opts)
  local result = Promise.spawn(
    ---@return boolean
    function()
      local notes = bindings[target_directory(opts)]
      local binding = notes and notes[opts.key]
      if not binding or not binding.running then
        return false
      end
      local request = binding.interrupting
      if not request then
        request = binding.running:interrupt():finally(function()
          binding.interrupting = nil
        end)
        binding.interrupting = request
      end
      return request:await()
    end
  )
  result:catch(notify_failure)
  return result
end

return M
