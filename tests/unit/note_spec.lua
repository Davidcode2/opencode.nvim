local assert = require('luassert')
local Promise = require('opencode.promise')
local server_job = require('opencode.server_job')

describe('OpenCode note API', function()
  local note, original_ensure, original_notify, editor, creations, submissions, observations, startup, connection
  local notifications, interrupts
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

  local function gutter_marks()
    local namespace = vim.api.nvim_get_namespaces()['opencode.note.gutter']
    return vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(editor), namespace, 0, -1, { details = true })
  end

  local function emit_reply(id, text, input_id)
    local obs = observations[id]
    input_id = input_id or obs.input_id or 'user'
    obs.state.entry_order = { input_id, 'assistant' }
    obs.state.entries_by_id = {
      [input_id] = { kind = 'user', content = { { kind = 'text', text = 'private user text' } } },
      assistant = {
        kind = 'assistant',
        content = {
          { kind = 'reasoning', text = 'hidden reasoning' },
          { kind = 'text', text = text },
          { kind = 'tool', text = 'hidden tool' },
        },
      },
    }
    obs.changed(obs, 'messages')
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
    notifications, interrupts = {}, {}
    vim.notify = function(message)
      notifications[#notifications + 1] = message
    end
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
          state = {
            sync = { messages = { state = 'current' }, inbox = { state = 'current' } },
            entry_order = {},
            entries_by_id = {},
            permission_requests_by_id = {},
            question_requests_by_id = {},
          },
        }
        function obs:read()
          return self.state
        end
        function obs:watch(resources, changed)
          assert.same({ 'session', 'messages', 'inbox', 'permissions', 'questions' }, resources)
          self.changed = changed
          return function() end
        end
        function obs:submit(input, _, on_input_id)
          self.input_id = 'input-' .. (#submissions + 1)
          on_input_id(self.input_id)
          local completion = Promise.new()
          submissions[#submissions + 1] = { session = session.id, input = input, completion = completion }
          return Promise.new():resolve({ completion = completion })
        end
        function obs:interrupt()
          local result = Promise.new()
          interrupts[#interrupts + 1] = { session = session.id, result = result }
          return result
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
    assert.is_false(note.cancel(target):wait())
    assert.same({}, creations)
  end)

  it('streams only replies while hidden, preserves focus, and reuses the session', function()
    local prompt = '/literal @mention\n  Preserve whitespace.  '
    local sent = send(prompt)
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.is_not_nil(reply_window())
    assert.same({}, creations)
    assert.equals('⋮ ', gutter_marks()[1][4].sign_text)
    startup:resolve(connection)
    expect_submissions(1)
    assert.same({ agent = 'plan' }, creations[1].input)
    assert.same({ directory = '/notes' }, creations[1].location)
    assert.same({ text = prompt, context = {}, files = {}, agents = {} }, submissions[1].input)

    emit_reply('ses-1', '')
    assert.is_not_nil(gutter_marks()[1])
    emit_reply('ses-1', 'Part')
    assert.same({}, gutter_marks())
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

    local previous_input = observations['ses-1'].input_id
    local next_prompt = send('Follow up')
    expect_submissions(2)
    assert.equals('ses-1', submissions[2].session)
    assert.equals(1, #creations)
    emit_reply('ses-1', 'Partial\nreply', previous_input)
    assert.is_not_nil(gutter_marks()[1])
    finish(2)
    next_prompt:wait()
    assert.same({}, gutter_marks())
  end)

  it('clears the gutter if session startup fails', function()
    local sent = send('Start a session')
    assert.is_not_nil(gutter_marks()[1])
    startup:reject('startup failed')
    assert.has_error(function()
      sent:wait()
    end, 'startup failed')
    assert.same({}, gutter_marks())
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

  it('switches the reply and next prompt to the selected session after an in-flight turn', function()
    startup:resolve(connection)
    local first = send('First')
    expect_submissions(1)
    emit_reply('ses-1', 'Original reply')
    local function choose()
      return { id = 'existing', location = { directory = '/different' } }
    end
    assert.has_error(function()
      note.select(target, choose):wait()
    end, 'This OpenCode note is busy')
    assert.equals('ses-1', note.session(target).id)
    finish(1)
    first:wait()

    note.select(target, choose):wait()
    assert.same({ '' }, reply_text())
    assert.equals(editor, vim.api.nvim_get_current_win())
    emit_reply('existing', 'Selected history')
    assert.same({ 'Selected history' }, reply_text())
    local second = send('Follow up')
    expect_submissions(2)
    assert.equals('existing', submissions[2].session)
    assert.equals(1, #creations)
    finish(2)
    second:wait()
  end)

  it('notifies for pending interactions even while hidden without changing the reply', function()
    local sent = send('Need a decision')
    startup:resolve(connection)
    expect_submissions(1)
    emit_reply('ses-1', 'Before the question')
    assert.is_false(note.toggle(target))

    local observation = observations['ses-1']
    observation.state.question_requests_by_id.form = { status = 'pending' }
    observation.changed(observation, 'questions')
    observation.changed(observation, 'questions')
    observation.state.question_requests_by_id.form.status = 'answered'
    observation.changed(observation, 'questions')
    observation.state.permission_requests_by_id.permission = { status = 'pending' }
    observation.changed(observation, 'permissions')
    assert.same({
      'OpenCode note (idea.md): waiting for a question to be answered',
      'OpenCode note (idea.md): waiting for permission',
    }, notifications)
    assert.is_nil(reply_window())
    assert.is_false(sent:is_resolved())
    assert.is_true(note.toggle(target))
    assert.same({ 'Before the question' }, reply_text())
    finish(1)
    sent:wait()
  end)

  it('sends several prompts on the same note in parallel', function()
    local first = send('First')
    local second = send('Second')
    startup:resolve(connection)
    expect_submissions(2)
    assert.equals('ses-1', submissions[1].session)
    assert.equals('ses-1', submissions[2].session)
    assert.equals(1, #creations)
    assert.is_false(first:is_resolved())
    assert.is_false(second:is_resolved())

    emit_reply('ses-1', 'First reply', 'input-1')
    assert.equals(1, #gutter_marks())
    assert.has_error(function()
      note
        .select(target, function()
          return { id = 'existing', location = { directory = '/notes' } }
        end)
        :wait()
    end, 'This OpenCode note is busy')

    finish(1)
    first:wait()
    assert.is_false(second:is_resolved())
    local cancelled = note.cancel(target)
    assert.equals(1, #interrupts)
    submissions[2].completion:resolve({ kind = 'session_idle', outcome = 'interrupted' })
    assert.has_error(function()
      second:wait()
    end, 'Note prompt interrupted')
    interrupts[1].result:resolve(true)
    assert.is_true(cancelled:wait())
    assert.same({}, gutter_marks())
  end)

  it('interrupts only the requested note from the source window', function()
    local first = send('First')
    local second = send('Second', { key = 'another-note', directory = '/notes' })
    startup:resolve(connection)
    expect_submissions(2)
    assert.is_false(note.cancel({ key = target.key, directory = '/elsewhere' }):wait())

    local cancelled = note.cancel(target)
    local repeated = note.cancel(target)
    assert.equals(1, #interrupts)
    assert.equals(submissions[1].session, interrupts[1].session)
    submissions[1].completion:resolve({ kind = 'session_idle', outcome = 'interrupted' })
    assert.has_error(function()
      first:wait()
    end, 'Note prompt interrupted')
    assert.equals(1, #gutter_marks())
    assert.has_error(function()
      send('Too early'):wait()
    end, 'This OpenCode note already has a prompt in progress')
    interrupts[1].result:resolve(true)
    assert.is_true(cancelled:wait())
    assert.is_true(repeated:wait())
    assert.is_false(note.cancel(target):wait())
    assert.is_false(second:is_resolved())
    assert.equals(editor, vim.api.nvim_get_current_win())
    assert.same({ '' }, reply_text())
    finish(2)
    second:wait()
  end)
end)
