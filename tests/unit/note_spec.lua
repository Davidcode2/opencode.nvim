local assert = require('luassert')
local Promise = require('opencode.promise')
local server_job = require('opencode.server_job')

describe('OpenCode note API', function()
  local note, original_ensure, original_notify, editor, creations, submissions, observations, startup, connection
  local target = { key = '/notes/idea.md', directory = '/notes' }

  local function send(prompt, opts)
    return note.send(vim.tbl_extend('force', opts or target, { prompt = prompt }))
  end

  local function reply_window()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win ~= editor then
        return win
      end
    end
  end

  local function reply_text()
    local win = reply_window()
    assert.is_number(win)
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end

  local function emit_reply(id, text)
    local obs = observations[id]
    obs.state.entry_order = { 'user', 'assistant' }
    obs.state.entries_by_id = {
      user = { kind = 'user', content = { { kind = 'text', text = 'private user text' } } },
      assistant = {
        kind = 'assistant',
        content = {
          { kind = 'reasoning', text = 'hidden reasoning' },
          { kind = 'text', text = text },
          { kind = 'tool', text = 'hidden tool' },
        },
      },
    }
    obs.changed(obs)
  end

  local function expect_submissions(count)
    assert.is_true(vim.wait(1000, function()
      return #submissions == count
    end))
  end

  local function finish(index)
    submissions[index].completion:resolve({ kind = 'session_idle', outcome = 'succeeded' })
  end

  before_each(function()
    original_ensure = server_job.ensure_server
    original_notify = vim.notify
    vim.notify = function() end
    package.loaded['opencode.note'] = nil
    note = require('opencode.note')
    editor = vim.api.nvim_get_current_win()
    creations, submissions, observations, startup = {}, {}, {}, Promise.new()
    server_job.ensure_server = function()
      return startup
    end
    connection = { protocol = 'v2', operations = {} }
    connection.operations.create_session = function(_, location, input)
      creations[#creations + 1] = { location = location, input = input }
      return Promise.new():resolve({ id = 'ses-' .. #creations, location = location })
    end
    function connection:observe(session)
      if not observations[session.id] then
        local obs = {
          state = { sync = { messages = { state = 'current' } }, entry_order = {}, entries_by_id = {} },
        }
        function obs:read()
          return self.state
        end
        function obs:watch(resources, changed)
          assert.same({ 'messages' }, resources)
          self.changed = changed
          return function() end
        end
        function obs:submit(input)
          local completion = Promise.new()
          submissions[#submissions + 1] = { session = session.id, input = input, completion = completion }
          return Promise.new():resolve({ completion = completion })
        end
        observations[session.id] = obs
      end
      return observations[session.id]
    end
  end)

  after_each(function()
    vim.notify = original_notify
    server_job.ensure_server = original_ensure
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win ~= editor then
        vim.api.nvim_win_close(win, true)
      end
    end
    package.loaded['opencode.note'] = nil
  end)

  it('toggles an empty read-only split without moving focus or starting a session', function()
    server_job.ensure_server = function()
      error('toggle must not start a server')
    end
    assert.is_true(note.toggle(target))
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.same({ '' }, reply_text())
    local buf = vim.api.nvim_win_get_buf(reply_window())
    assert.is_false(vim.bo[buf].modifiable)
    assert.equals('nofile', vim.bo[buf].buftype)
    assert.is_false(note.toggle(target))
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.is_nil(reply_window())
    assert.same({}, creations)
  end)

  it('streams only replies while hidden, preserves focus, and reuses the session', function()
    local prompt = '/literal @mention\n  Preserve whitespace.  '
    local sent = send(prompt)
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.is_not_nil(reply_window())
    assert.same({}, creations)
    startup:resolve(connection)
    expect_submissions(1)
    assert.same({ title = 'Neovim note', agent = 'plan' }, creations[1].input)
    assert.same({ directory = '/notes' }, creations[1].location)
    assert.same({ text = prompt, context = {}, files = {}, agents = {} }, submissions[1].input)

    emit_reply('ses-1', 'Part')
    assert.same({ 'Part' }, reply_text())
    assert.is_false(note.toggle(target))
    emit_reply('ses-1', 'Partial\nreply')
    assert.is_false(sent:is_resolved())
    finish(1)
    sent:wait()
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.is_nil(reply_window())
    assert.is_true(note.toggle(target))
    assert.same({ 'Partial', 'reply' }, reply_text())

    local next_prompt = send('Follow up')
    expect_submissions(2)
    assert.equals('ses-1', submissions[2].session)
    assert.equals(1, #creations)
    finish(2)
    next_prompt:wait()
  end)

  it('keeps note keys and directories separate during concurrent requests', function()
    local first = send('First')
    local second = send('Second', { key = 'another-note', directory = '/notes' })
    local third = send('Third', { key = target.key, directory = '/elsewhere' })
    startup:resolve(connection)
    expect_submissions(3)
    assert.equals(3, #creations)
    assert.equals(2, #vim.api.nvim_tabpage_list_wins(0))
    for index, submission in ipairs(submissions) do
      emit_reply(submission.session, submission.input.text .. ' reply')
      finish(index)
    end
    first:wait()
    second:wait()
    third:wait()
    assert.same({ 'Third reply' }, reply_text())
    assert.is_true(note.toggle(target))
    assert.same({ 'First reply' }, reply_text())
    assert.equals(editor, vim.api.nvim_get_current_win())
  end)
end)
