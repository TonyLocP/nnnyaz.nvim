-- nnnyaz integration: open the nnnyaz terminal file manager in a float.
-- Chosen files (Enter) are opened in Neovim. Quitting (q) just closes the float.
--
-- Neovim's terminal (libvterm) drops kitty graphics data, so image previews
-- cannot go through the pty. The plugin opens a loopback socket, nnnyaz sends
-- its kitty frames there, and the plugin forwards them to the outer terminal
-- with nvim_ui_send. The pty only carries the placeholder cells.
local M = {}

local uv = vim.uv or vim.loop
local ESC = "\27"

local function has_env(name)
  local value = vim.env[name]
  return value ~= nil and value ~= ""
end

local function tmux_active()
  return has_env("TMUX")
end

local function tmux_query(format)
  local args = { "tmux", "display-message", "-p" }
  if has_env("TMUX_PANE") then
    vim.list_extend(args, { "-t", vim.env.TMUX_PANE })
  end
  args[#args + 1] = format
  local out = vim.fn.system(args)
  if vim.v.shell_error == 0 then
    return vim.trim(out)
  end
end

local function tmux_client_term()
  return tmux_query("#{client_termname}")
end

-- True when tmux itself draws sixel (tmux 3.8 with sixel support) and the
-- attached client advertised sixel. Plain sixels then go straight to tmux.
local function tmux_sixel_native()
  if not tmux_active() then
    return false
  end
  local out = tmux_query("#{sixel_support}|#{client_termfeatures}")
  if not out then
    return false
  end
  local support, features = out:match("^([^|]*)|(.*)$")
  if support ~= "1" or not features then
    return false
  end
  for feature in features:gmatch("[^,]+") do
    if feature == "sixel" then
      return true
    end
  end
  return false
end

local function is_kitty_name(name)
  if not name then
    return false
  end
  name = name:lower()
  return name:find("kitty", 1, true) ~= nil
    or name:find("ghostty", 1, true) ~= nil
    or name:find("wezterm", 1, true) ~= nil
end

-- Graphics protocol of the outer terminal: "kitty", "sixel", or nil.
-- foot and other sixel terminals have no kitty graphics support.
local function image_protocol()
  -- Under tmux the attached client is what draws, not the pane's TERM or
  -- variables inherited from wherever the tmux server started.
  local client = tmux_active() and (tmux_client_term() or "") or ""
  if is_kitty_name(client) then
    return "kitty"
  end
  local function is_sixel_name(name)
    name = (name or ""):lower()
    return name:find("foot", 1, true) ~= nil or name:find("sixel", 1, true) ~= nil
  end
  if is_sixel_name(client) then
    return "sixel"
  end
  if is_sixel_name(vim.env.TERM) or is_sixel_name(vim.env.TERM_PROGRAM) then
    return "sixel"
  end
  if is_kitty_name(vim.env.TERM) or is_kitty_name(vim.env.TERM_PROGRAM) then
    return "kitty"
  end
  if has_env("KITTY_WINDOW_ID") or has_env("GHOSTTY_RESOURCES_DIR") or has_env("WEZTERM_PANE") then
    return "kitty"
  end
  local ok, image = pcall(require, "snacks.image")
  if ok and type(image.supports_terminal) == "function" then
    local ok2, supported = pcall(image.supports_terminal)
    if ok2 and supported then
      return "kitty"
    end
  end
end

-- Cell size in pixels, asked from tmux when inside it, else TIOCGWINSZ on the
-- outer terminal.
local function cell_size()
  if tmux_active() then
    local out = tmux_query("#{client_cell_width}x#{client_cell_height}")
    if out then
      local w, h = out:match("^(%d+)x(%d+)$")
      w, h = tonumber(w), tonumber(h)
      if w and h and w > 0 and h > 0 then
        return w, h
      end
    end
  end
  local ok, w, h = pcall(function()
    local ffi = require("ffi")
    pcall(ffi.cdef, [[
      typedef struct {
        unsigned short nnnyaz_row;
        unsigned short nnnyaz_col;
        unsigned short nnnyaz_xpixel;
        unsigned short nnnyaz_ypixel;
      } nnnyaz_winsize;
      int ioctl(int, int, ...);
    ]])
    local sz = ffi.new("nnnyaz_winsize")
    local request = 0x5413
    if vim.fn.has("mac") == 1 or vim.fn.has("bsd") == 1 then
      request = 0x40087468
    end
    if ffi.C.ioctl(1, request, sz) ~= 0 then
      return nil
    end
    if sz.nnnyaz_col == 0 or sz.nnnyaz_row == 0 then
      return nil
    end
    if sz.nnnyaz_xpixel == 0 or sz.nnnyaz_ypixel == 0 then
      return nil
    end
    return math.floor(sz.nnnyaz_xpixel / sz.nnnyaz_col), math.floor(sz.nnnyaz_ypixel / sz.nnnyaz_row)
  end)
  if ok and w and h and w > 0 and h > 0 then
    return w, h
  end
  return 9, 18
end

local function tmux_target()
  if has_env("TMUX_PANE") then
    return { "-t", vim.env.TMUX_PANE }
  end
  return {}
end

-- Return the pane-local option value, or nil when the option is unset.
local function tmux_pane_option(name)
  local args = { "tmux", "show-options", "-p", "-v" }
  vim.list_extend(args, tmux_target())
  args[#args + 1] = name
  local out = vim.fn.system(args)
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return vim.trim(out)
end

local function tmux_global_option(name)
  local out = vim.fn.system({ "tmux", "show-options", "-g", "-v", name })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return vim.trim(out)
end

-- Enable pane passthrough only when it is effectively off. Returns the
-- original pane-local value (nil = unset) when this call changed it, or false
-- when nothing had to change.
local function tmux_passthrough_enable()
  if not tmux_active() then
    return false
  end
  local pane = tmux_pane_option("allow-passthrough")
  local effective = pane
  if effective == nil or effective == "" then
    effective = tmux_global_option("allow-passthrough")
  end
  if effective == "on" or effective == "all" then
    return false
  end
  local args = { "tmux", "set", "-p" }
  vim.list_extend(args, tmux_target())
  vim.list_extend(args, { "allow-passthrough", "on" })
  vim.fn.system(args)
  return pane or ""
end

local function tmux_passthrough_restore(original)
  if original == false or not tmux_active() then
    return
  end
  local args = { "tmux", "set", original == "" and "-pu" or "-p" }
  vim.list_extend(args, tmux_target())
  if original == "" then
    args[#args + 1] = "allow-passthrough"
  else
    vim.list_extend(args, { "allow-passthrough", original })
  end
  pcall(vim.fn.system, args)
end

-- Wrap a frame for tmux passthrough (every ESC must be doubled inside DCS).
local function for_terminal(frame, tmux)
  if not tmux then
    return frame
  end
  return ESC .. "Ptmux;" .. frame:gsub(ESC, ESC .. ESC) .. ESC .. "\\"
end

local function send_to_terminal(state, frame)
  local data = for_terminal(frame, state.wrap)
  if vim.api.nvim_ui_send then
    local ok, err = pcall(vim.api.nvim_ui_send, data)
    if not ok and not state.send_err then
      state.send_err = true
      vim.notify("nnnyaz relay: " .. tostring(err), vim.log.levels.WARN)
    end
  else
    pcall(function()
      io.stdout:write(data)
      io.stdout:flush()
    end)
  end
end

-- Send accumulated frames in one call. A big image is ~1900 kitty frames;
-- sending each frame separately floods libuv with nvim_ui_send calls, so
-- batching keeps the UI responsive and avoids crashing in tmux.
local MAX_BATCH_FRAMES = 16

local function flush_terminal(state)
  local pending = state.pending
  if not pending or #pending == 0 then
    state.pending = nil
    return
  end
  state.pending = nil
  send_to_terminal(state, table.concat(pending))
end

local function emit(state, frame)
  local pending = state.pending
  if not pending then
    pending = {}
    state.pending = pending
  end
  pending[#pending + 1] = frame
  if #pending >= MAX_BATCH_FRAMES then
    flush_terminal(state)
  end
end

-- Split the relay stream into complete frames. Kitty frames are
-- `ESC_G...ESC\`; sixel draw/clear blocks are `ESC7...ESC8`.
local function earliest(buf, a, b)
  local pa = buf:find(a, 1, true)
  local pb = buf:find(b, 1, true)
  if pa and pb then
    return (pa < pb) and a or b, math.min(pa, pb)
  end
  return pa and a or (pb and b), pa or pb
end

local function push_frames(buf, chunk)
  local data = buf .. chunk
  local events = {}
  -- Move a cursor through the buffer instead of rebuilding it for every
  -- frame; the old version copied the whole remaining image per frame.
  local pos = 1
  local kitty_start = ESC .. "_G"
  local sixel_start = ESC .. "7"
  while true do
    local pk = data:find(kitty_start, pos, true)
    local ps = data:find(sixel_start, pos, true)
    local start, kind
    if pk and ps then
      kind, start = (pk < ps) and "kitty" or "sixel", math.min(pk, ps)
    elseif pk then
      kind, start = "kitty", pk
    elseif ps then
      kind, start = "sixel", ps
    else
      local tail = data:sub(pos)
      return events, (tail:sub(-1) == ESC and ESC or "")
    end
    if kind == "kitty" then
      local finish = data:find(ESC .. "\\", start + 3, true)
      if not finish then
        return events, data:sub(start)
      end
      events[#events + 1] = { kind = "kitty", data = data:sub(start, finish + 1) }
      pos = finish + 2
    else
      local finish = data:find(ESC .. "8", start + 2, true)
      if not finish then
        return events, data:sub(start)
      end
      events[#events + 1] = { kind = "sixel", data = data:sub(start, finish + 1) }
      pos = finish + 2
    end
  end
end

local function parse_control(frame)
  local inner = frame:sub(#(ESC .. "_G") + 1, -3)
  local control = inner:match("^([^;]*)")
  local kv = {}
  for key, value in control:gmatch("([%w_]+)=([^,]*)") do
    kv[key] = value
  end
  return kv
end

local function relay_ack(state, id)
  if state.client and not state.client:is_closing() then
    pcall(function()
      state.client:write("A" .. id .. "\n")
    end)
  end
end

-- Forward one frame, track image ids, and acknowledge finished transmits.
local function relay_frame(state, frame)
  local kv = parse_control(frame)
  local id = tonumber(kv.i)
  emit(state, frame)

  if kv.d then
    -- Image deletion (d=i/d=I with image id, or d=A for all).
    if kv.d == "A" then
      state.images = {}
    elseif id then
      state.images[id] = nil
    end
    -- Flush so the delete reaches the terminal before new placeholders.
    flush_terminal(state)
    return
  end

  if kv.a == "T" and id then
    state.images[id] = true
    state.tx_id = id
  end
  if kv.m then
    -- Continuation chunks only carry m=; ack once the last chunk is sent.
    if kv.m == "0" and state.tx_id then
      flush_terminal(state)
      relay_ack(state, state.tx_id)
      state.tx_id = nil
    end
  elseif kv.a == "T" and id then
    -- Single-frame transmit without an m flag.
    flush_terminal(state)
    relay_ack(state, id)
    state.tx_id = nil
  end
end

-- Forward a sixel draw/clear block. nnnyaz positions are relative to its own
-- viewport (the float's terminal buffer), so move the cursor to the float's
-- place on the outer terminal before painting.
local function relay_sixel(state, block)
  local row_offset = state.row_offset or 0
  local col_offset = state.col_offset or 0
  local translated = block:gsub(ESC .. "%[(%d+);(%d+)H", function(row, col)
    return ESC .. "[" .. (tonumber(row) + row_offset) .. ";" .. (tonumber(col) + col_offset) .. "H"
  end)
  emit(state, translated)
  -- Each strip is near tmux's DCS size limit (and each clear block can be
  -- large), so never combine several sixel blocks into one tmux wrapper.
  flush_terminal(state)

  if not block:find(ESC .. "P", 1, true) then
    -- Clear block: no sixel left on screen.
    state.sixel = nil
    return
  end
  local px_w, px_h = block:match('"1;1;(%d+);(%d+)')
  local row, col = translated:match(ESC .. "%[(%d+);(%d+)H")
  if px_w and row then
    local cw, ch = state.cell_w or 9, state.cell_h or 18
    local sh = math.max(1, math.ceil(tonumber(px_h) / ch))
    local sw = math.max(1, math.ceil(tonumber(px_w) / cw))
    row, col = tonumber(row), tonumber(col)
    local old = state.sixel
    if old then
      -- A tall image is sent as several horizontal strips; remember the
      -- union so closing the float clears every strip.
      local top = math.min(old.row, row)
      local left = math.min(old.col, col)
      local bottom = math.max(old.row + old.height, row + sh)
      local right = math.max(old.col + old.width, col + sw)
      state.sixel = { row = top, col = left, width = right - left, height = bottom - top }
    else
      state.sixel = { row = row, col = col, width = sw, height = sh }
    end
  end
end

local function relay_chunk(state, data)
  local events, buf = push_frames(state.buf or "", data)
  state.buf = buf
  for _, event in ipairs(events) do
    if event.kind == "kitty" then
      relay_frame(state, event.data)
    else
      relay_sixel(state, event.data)
    end
  end
  if not state.stopped then
    flush_terminal(state)
  end
end

local function relay_auth(state, data)
  local line_end = data:find("\n", 1, true)
  if not line_end then
    state.auth_buf = (state.auth_buf or "") .. data
    return
  end
  local line = ((state.auth_buf or "") .. data:sub(1, line_end - 1))
  state.auth_buf = nil
  local rest = data:sub(line_end + 1)
  if line ~= state.token then
    if state.client and not state.client:is_closing() then
      state.client:close()
    end
    return
  end
  state.authed = true
  if rest ~= "" then
    vim.schedule(function()
      local ok, err = pcall(relay_chunk, state, rest)
      if not ok and not state.err_shown then
        state.err_shown = true
        vim.notify("nnnyaz relay: " .. tostring(err), vim.log.levels.ERROR)
      end
    end)
  end
end

-- Bind a loopback server, make a token, and accept one client (nnnyaz).
local function start_relay(state)
  local server = uv.new_tcp()
  if not server then
    return false
  end
  local ok = pcall(function()
    server:bind("127.0.0.1", 0)
    server:listen(1, function(err)
      if err or state.client then
        return
      end
      local client = uv.new_tcp()
      local ok_accept, accept_err = pcall(function()
        server:accept(client)
      end)
      if not ok_accept then
        pcall(function()
          client:close()
        end)
        return
      end
      state.client = client
      -- Close the server after the single client connects.
      if state.server and not state.server:is_closing() then
        state.server:close()
      end
      state.server = nil
      client:read_start(function(read_err, data)
        if read_err or not data then
          if client and not client:is_closing() then
            client:close()
          end
          return
        end
        vim.schedule(function()
          if state.stopped then
            return
          end
          local ok, err = pcall(function()
            if not state.authed then
              relay_auth(state, data)
            else
              relay_chunk(state, data)
            end
          end)
          if not ok and not state.err_shown then
            state.err_shown = true
            vim.notify("nnnyaz relay: " .. tostring(err), vim.log.levels.ERROR)
          end
        end)
      end)
    end)
  end)
  if not ok then
    pcall(function()
      server:close()
    end)
    return false
  end
  local addr = server:getsockname()
  if not addr or not addr.port then
    pcall(function()
      server:close()
    end)
    return false
  end
  state.server = server
  state.port = addr.port
  state.token = vim.fn.sha256(tostring(uv.hrtime()) .. tostring(math.random()) .. tostring({}) )
  state.buf = ""
  state.images = {}
  return true
end

-- Free every image id still on the outer terminal and close the sockets.
local function stop_relay(state)
  state.stopped = true
  state.pending = nil
  state.buf = ""
  -- nnnyaz has usually closed the socket already, so send the delete frames
  -- to the outer terminal directly for every image id still on screen.
  if state.authed then
    for id in pairs(state.images or {}) do
      local frame = ESC .. "_Ga=d,d=I,i=" .. id .. ESC .. "\\"
      pcall(send_to_terminal, state, frame)
    end
  end
  -- Sixel images are painted on screen cells, so clear the last one with
  -- spaces before the float closes.
  if state.proto == "sixel" and state.sixel then
    local s = state.sixel
    local parts = { ESC .. "7", ESC .. "[0m" }
    local spaces = string.rep(" ", s.width)
    for y = s.row, s.row + s.height - 1 do
      parts[#parts + 1] = ESC .. "[" .. y .. ";" .. s.col .. "H" .. spaces
    end
    parts[#parts + 1] = ESC .. "8"
    pcall(send_to_terminal, state, table.concat(parts))
    state.sixel = nil
  end
  if state.client and not state.client:is_closing() then
    pcall(function()
      state.client:close()
    end)
  end
  if state.server and not state.server:is_closing() then
    pcall(function()
      state.server:close()
    end)
  end
  state.client = nil
  state.server = nil
  if state.passthrough_original ~= nil then
    pcall(tmux_passthrough_restore, state.passthrough_original)
    state.passthrough_original = nil
  end
end

function M.open()
  if vim.fn.executable("nnnyaz") == 0 then
    vim.notify("nnnyaz not found on PATH", vim.log.levels.ERROR)
    return
  end

  local dir = vim.fn.getcwd()
  local name = vim.api.nvim_buf_get_name(0)
  if name ~= "" and vim.fn.isdirectory(vim.fn.fnamemodify(name, ":p:h")) == 1 then
    dir = vim.fn.fnamemodify(name, ":p:h")
  end

  local chooser = vim.fn.tempname()
  local state = { done = false, tx_id = nil, tmux = tmux_active() }

  local env = { NNNYAZ_IMAGE_PROTOCOL = "none" }
  local proto = image_protocol()
  local relay_on = proto ~= nil and start_relay(state)
  if relay_on then
    state.proto = proto
    if state.tmux then
      -- tmux 3.8 draws sixel itself, so foot needs neither passthrough nor
      -- wrapping. Kitty graphics and old tmux sixel builds still wrap.
      state.native_sixel = proto == "sixel" and tmux_sixel_native()
      state.wrap = not state.native_sixel
      if state.wrap then
        state.passthrough_original = tmux_passthrough_enable()
      end
    end
    local cw, ch = cell_size()
    state.cell_w, state.cell_h = cw, ch
    env = {
      NNNYAZ_IMAGE_PROTOCOL = proto,
      NNNYAZ_GRAPHICS_PORT = tostring(state.port),
      NNNYAZ_GRAPHICS_TOKEN = state.token,
      NNNYAZ_CELL_SIZE = cw .. "x" .. ch,
    }
    if proto == "kitty" then
      -- The nnnyaz child sees TERM=xterm-256color from Neovim's terminal, so
      -- tell it directly when the outer terminal supports local file reads.
      local names = table.concat({
        state.tmux and (tmux_client_term() or "") or "",
        vim.env.TERM or "",
        vim.env.TERM_PROGRAM or "",
      }, " "):lower()
      if
        names:find("ghostty", 1, true)
        or names:find("kitty", 1, true)
        or has_env("GHOSTTY_RESOURCES_DIR")
        or has_env("KITTY_WINDOW_ID")
      then
        env.NNNYAZ_FILE_TRANSFER = "1"
      end
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false

  -- Hide the statusline bar (which would show the terminal buffer name)
  -- while the float is open; restore it when nnnyaz closes.
  local prev_laststatus = vim.o.laststatus
  vim.o.laststatus = 0

  local win = Snacks.win({
    buf = buf,
    style = "float",
    width = 0.9,
    height = 0.9,
    border = "single",
    enter = true,
    title = " nnnyaz ",
    title_pos = "center",
  })
  if relay_on and win and win.win then
    -- winrow/wincol include the border and are 1-based, so adding them to
    -- nnnyaz's 1-based positions lands on the float's text area. The buffer
    -- text starts after the gutter (textoff).
    local info = vim.fn.getwininfo(win.win)[1]
    if info then
      state.row_offset = info.winrow
      state.col_offset = info.wincol + (info.textoff or 0)
    end
  end

  local job = vim.fn.jobstart({ "nnnyaz", "--chooser-file", chooser, dir }, {
    term = true,
    buffer = buf,
    cwd = dir,
    env = env,
    on_exit = function()
      vim.schedule(function()
        if state.done then
          return
        end
        state.done = true
        stop_relay(state)
        vim.o.laststatus = prev_laststatus
        if win and win:valid() then
          win:close()
        end
        local paths = {}
        if vim.uv.fs_stat(chooser) then
          paths = vim.fn.readfile(chooser)
          os.remove(chooser)
        end
        for _, path in ipairs(paths) do
          if path ~= "" then
            vim.cmd.edit(vim.fn.fnameescape(path))
          end
        end
        vim.cmd.redraw()
      end)
    end,
  })
  if job <= 0 then
    stop_relay(state)
    vim.o.laststatus = prev_laststatus
    vim.notify("failed to start nnnyaz", vim.log.levels.ERROR)
    return
  end
  vim.cmd.startinsert()
end

return M
