local config = require('opencode.config')
local messaging = require('opencode.services.messaging')
local Promise = require('opencode.promise')
local session_runtime = require('opencode.services.session_runtime')
local util = require('opencode.util')

local M = {}

---@class OpencodeNoteTarget
---@field key string
---@field directory string

---@class OpencodeNotePrompt: OpencodeNoteTarget
---@field prompt string

---@class OpencodeNoteBinding
---@field session? OpencodeSession
---@field observation? OpencodeObservation
---@field unsubscribe? fun()
---@field buf? integer
---@field reply string
---@field pending? boolean

---@type table<string, table<string, OpencodeNoteBinding>>
local bindings = {}

---@type table<integer, {win: integer, buf: integer}>
local panes = {}

---@param opts OpencodeNoteTarget
---@return OpencodeNoteBinding, string
local function binding_for(opts)
  assert(opts.key ~= '', 'OpenCode note key cannot be empty')
  assert(opts.directory ~= '', 'OpenCode note directory cannot be empty')
  local directory = vim.fs.normalize(vim.fn.fnamemodify(opts.directory, ':p'))
  local notes = bindings[directory]
  if not notes then
    notes = {}
    bindings[directory] = notes
  end
  local binding = notes[opts.key]
  if not binding then
    binding = { reply = '' }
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
  local messages = {}
  for _, id in ipairs(state.entry_order) do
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

---@param binding OpencodeNoteBinding
---@param directory string
---@return OpencodeNoteSession
local function observe(binding, directory)
  local opened = session_runtime.open_note_session(directory, binding.session):await()
  binding.session = opened.session
  if opened.observation ~= binding.observation then
    if binding.unsubscribe then
      binding.unsubscribe()
    end
    binding.unsubscribe = opened.observation:watch({ 'messages' }, function(observation)
      update_reply(observation, binding)
    end)
    binding.observation = opened.observation
    update_reply(opened.observation, binding)
  end
  return opened
end

---@type fun(opts: OpencodeNotePrompt): Promise<OpencodeSubmissionCompletion>
local submit = Promise.async(
  ---@return OpencodeSubmissionCompletion
  function(opts)
    local prompt = opts.prompt
    assert(prompt:match('%S'), 'OpenCode note prompt cannot be empty')
    local allowed, reason = util.check_prompt_allowed(config.prompt_guard, {})
    assert(allowed, reason or 'Prompt denied by prompt_guard')
    local binding, directory = binding_for(opts)
    assert(not binding.pending, 'This OpenCode note already has a prompt in progress')
    show(binding, false)
    binding.pending = true
    local ok, completion = pcall(function()
      return messaging.send_note_prompt(observe(binding, directory), prompt):await()
    end)
    binding.pending = false
    if not ok then
      error(completion, 0)
    end
    ---@cast completion OpencodeSubmissionCompletion
    return completion
  end
)

---Send literal text to the note's session, opening its reply split without taking focus.
---One prompt can be in flight per note. The Promise rejects on invalid input or failure.
---@param opts OpencodeNotePrompt
---@return Promise<OpencodeSubmissionCompletion>
function M.send(opts)
  local result = submit(opts)
  result:catch(function(err)
    vim.notify('OpenCode note: ' .. (type(err) == 'string' and err or vim.inspect(err)), vim.log.levels.ERROR)
  end)
  return result
end

return M
