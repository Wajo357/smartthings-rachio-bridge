local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local cosock = require "cosock"
local socket = require "cosock.socket"
local http = require "cosock.socket.http"
local ltn12 = require "ltn12"
local json = require "st.json"
local log = require "log"

local run_duration_cap = capabilities["yellowdrum27443.runDuration"]
local rain_delay_cap = capabilities["yellowdrum27443.rainDelay"]

local PARENT_DNI = "wajo357-rachio-bridge"
local CTRL_PROFILE = "rachio-controller-v5"
local ZONE_PROFILE = "rachio-zone-v3"
local UDP_PORT = 5067
local HTTP_TIMEOUT = 4
local CMD_HOLD_SEC = 8

local discovered_ip = nil
local sync_loop_started = false

local function emit_delta(device, key, cap_event)
  local raw_val = cap_event.value
  local val_str = type(raw_val) == "table" and tostring(raw_val.value) or tostring(raw_val)
  local field = "ev_" .. key
  if device:get_field(field) ~= val_str then
    device:set_field(field, val_str, { persist = false })
    device:emit_event(cap_event)
  end
end

local function clear_ev_fields(device)
  device:set_field("ev_switch", nil, { persist = false })
  device:set_field("ev_valve", nil, { persist = false })
  device:set_field("ev_duration", nil, { persist = false })
  device:set_field("ev_rain_delay", nil, { persist = false })
end

local function set_cmd_hold(device, key)
  device:set_field("cmd_ts_" .. key, os.time(), { persist = false })
end

local function is_cmd_held(device, key)
  local ts = device:get_field("cmd_ts_" .. key)
  return ts ~= nil and (os.time() - ts) < CMD_HOLD_SEC
end

local function get_parent(driver)
  for _, dev in ipairs(driver:get_devices()) do
    if dev.device_network_id == PARENT_DNI then
      return dev
    end
  end
  return nil
end

local function get_bridge_url(parent)
  local prefs = (parent and parent.preferences) or {}
  local ip = prefs.bridgeIpOverride
  if not ip or ip == "" then
    ip = discovered_ip or (parent and parent:get_field("discovered_ip"))
  end
  if not ip or ip == "" then
    return nil
  end
  local port = tonumber(prefs.bridgePort) or 5066
  return string.format("http://%s:%d", ip, port)
end

local function discover_bridge_udp()
  local udp = socket.udp()
  udp:setoption("broadcast", true)
  udp:settimeout(2)
  udp:sendto("DISCOVER_RACHIO_BRIDGE", "255.255.255.255", UDP_PORT)
  local data, ip = udp:receivefrom()
  pcall(function() udp:close() end)
  if data and ip then
    local ok, parsed = pcall(json.decode, data)
    if ok and parsed and parsed.service == "rachio-bridge" then
      discovered_ip = ip
      log.info("Discovered Rachio Pi Bridge at " .. ip)
      return ip
    end
  end
  return nil
end

local function http_get_json(url)
  local resp_chunks = {}
  local _, code = http.request({
    url = url,
    method = "GET",
    sink = ltn12.sink.table(resp_chunks),
    timeout = HTTP_TIMEOUT,
  })
  if code == 200 then
    local ok, parsed = pcall(json.decode, table.concat(resp_chunks))
    if ok then return parsed end
  end
  return nil
end

local function http_post_json(url, body_tbl)
  local body_str = json.encode(body_tbl)
  local resp_chunks = {}
  local _, code = http.request({
    url = url,
    method = "POST",
    headers = {
      ["Content-Type"] = "application/json",
      ["Content-Length"] = tostring(#body_str),
    },
    source = ltn12.source.string(body_str),
    sink = ltn12.sink.table(resp_chunks),
    timeout = HTTP_TIMEOUT,
  })
  return code == 200
end

local function find_child(driver, rachio_id)
  local dni = "rachio-" .. tostring(rachio_id)
  for _, dev in ipairs(driver:get_devices()) do
    if dev.device_network_id == dni then
      return dev
    end
  end
  return nil
end

local function apply_item_state(device, item)
  if item.online then
    device:online()
  else
    device:offline()
  end

  if not is_cmd_held(device, "switch") then
    if item.switch == "on" then
      emit_delta(device, "switch", capabilities.switch.switch.on())
    else
      emit_delta(device, "switch", capabilities.switch.switch.off())
    end
  end

  if not is_cmd_held(device, "valve") then
    if item.valve == "open" then
      emit_delta(device, "valve", capabilities.valve.valve.open())
    else
      emit_delta(device, "valve", capabilities.valve.valve.closed())
    end
  end

  if item.category == "zone" and item.level ~= nil and not is_cmd_held(device, "duration") then
    emit_delta(device, "duration", run_duration_cap.duration({ value = tonumber(item.level), unit = "min" }))
  elseif item.category == "controller" and item.level ~= nil and not is_cmd_held(device, "rain_delay") then
    emit_delta(device, "rain_delay", rain_delay_cap.hours({ value = tonumber(item.level), unit = "hr" }))
  end
end

local function sync_devices(driver, parent)
  local base_url = get_bridge_url(parent)
  if not base_url then
    discover_bridge_udp()
    base_url = get_bridge_url(parent)
    if not base_url then return end
  end

  local payload = http_get_json(base_url .. "/api/devices")
  if not payload or not payload.devices then
    return
  end

  local primary_ctrl_assigned = false

  for _, item in ipairs(payload.devices) do
    if item.category == "controller" and not primary_ctrl_assigned then
      primary_ctrl_assigned = true
      parent:set_field("rachio_id", item.id, { persist = true })
      if parent:get_field("migrated_prof") ~= CTRL_PROFILE then
        parent:try_update_metadata({ profile = CTRL_PROFILE, label = item.name })
        parent:set_field("migrated_prof", CTRL_PROFILE, { persist = true })
        clear_ev_fields(parent)
      end
      apply_item_state(parent, item)
    else
      local child = find_child(driver, item.id)
      local prof = (item.category == "controller") and CTRL_PROFILE or ZONE_PROFILE
      if not child then
        local dni = "rachio-" .. tostring(item.id)
        log.info(string.format("Creating Rachio device: %s (%s)", item.name, dni))
        driver:try_create_device({
          type = "LAN",
          device_network_id = dni,
          label = item.name,
          profile = prof,
          manufacturer = "Rachio",
          model = item.model or "Rachio",
          parent_device_id = parent.id,
          vendor_provided_label = item.name,
        })
      else
        if child:get_field("migrated_prof") ~= prof then
          child:try_update_metadata({ profile = prof })
          child:set_field("migrated_prof", prof, { persist = true })
          clear_ev_fields(child)
        end
        apply_item_state(child, item)
      end
    end
  end
end

local function start_sync_loop(driver, parent)
  if sync_loop_started then return end
  sync_loop_started = true

  cosock.spawn(function()
    while sync_loop_started do
      sync_devices(driver, parent)
      local interval = (parent.preferences and tonumber(parent.preferences.pollInterval)) or 10
      socket.sleep(math.max(5, interval))
    end
  end, "rachio_sync_loop")
end

local function get_rachio_id(device)
  if device.device_network_id == PARENT_DNI then
    return device:get_field("rachio_id")
  end
  return device.device_network_id:match("^rachio%-(.+)$")
end

local function is_zone_device(device)
  local rid = get_rachio_id(device)
  return rid ~= nil and rid:match("^zone%-") ~= nil
end

local function dispatch_command(driver, device, command_name, value)
  local rachio_id = get_rachio_id(device)
  if not rachio_id then return end
  local parent = get_parent(driver)
  if not parent then return end

  cosock.spawn(function()
    local base_url = get_bridge_url(parent)
    if base_url then
      http_post_json(base_url .. "/api/command", {
        device_id = rachio_id,
        command = command_name,
        value = value,
      })
    end
  end, "rachio_cmd")
end

local function handle_on(driver, device)
  set_cmd_hold(device, "switch")
  emit_delta(device, "switch", capabilities.switch.switch.on())
  if is_zone_device(device) then
    set_cmd_hold(device, "valve")
    emit_delta(device, "valve", capabilities.valve.valve.open())
  end
  dispatch_command(driver, device, "on", nil)
end

local function handle_off(driver, device)
  set_cmd_hold(device, "switch")
  emit_delta(device, "switch", capabilities.switch.switch.off())
  if is_zone_device(device) then
    set_cmd_hold(device, "valve")
    emit_delta(device, "valve", capabilities.valve.valve.closed())
  end
  dispatch_command(driver, device, "off", nil)
end

local function handle_open(driver, device)
  set_cmd_hold(device, "switch")
  set_cmd_hold(device, "valve")
  emit_delta(device, "switch", capabilities.switch.switch.on())
  emit_delta(device, "valve", capabilities.valve.valve.open())
  dispatch_command(driver, device, "open", nil)
end

local function handle_close(driver, device)
  set_cmd_hold(device, "valve")
  emit_delta(device, "valve", capabilities.valve.valve.closed())
  if is_zone_device(device) then
    set_cmd_hold(device, "switch")
    emit_delta(device, "switch", capabilities.switch.switch.off())
  end
  dispatch_command(driver, device, "close", nil)
end

local function handle_set_duration(driver, device, cmd)
  local mins = math.max(1, math.min(180, math.floor(tonumber(cmd.args.duration) or 60)))
  set_cmd_hold(device, "duration")
  emit_delta(device, "duration", run_duration_cap.duration({ value = mins, unit = "min" }))
  dispatch_command(driver, device, "setLevel", mins)
end

local function handle_set_rain_delay(driver, device, cmd)
  local hrs = math.max(0, math.min(168, math.floor(tonumber(cmd.args.hours) or 0)))
  set_cmd_hold(device, "rain_delay")
  emit_delta(device, "rain_delay", rain_delay_cap.hours({ value = hrs, unit = "hr" }))
  dispatch_command(driver, device, "setLevel", hrs)
end

local function handle_refresh(driver, device)
  clear_ev_fields(device)
  local parent = get_parent(driver)
  if parent then
    cosock.spawn(function()
      sync_devices(driver, parent)
    end, "rachio_refresh")
  end
end

local function discovery_handler(driver, _, should_continue)
  discover_bridge_udp()
  if not get_parent(driver) then
    driver:try_create_device({
      type = "LAN",
      device_network_id = PARENT_DNI,
      label = "Rachio Controller",
      profile = CTRL_PROFILE,
      manufacturer = "Wajo357",
      model = "Rachio LAN Bridge",
      vendor_provided_label = "Rachio Controller",
    })
  end
end

local function device_init(driver, device)
  if device.device_network_id == PARENT_DNI then
    device:try_update_metadata({ profile = CTRL_PROFILE })
    if discovered_ip then
      device:set_field("discovered_ip", discovered_ip, { persist = true })
    end
    clear_ev_fields(device)
    device:online()
    start_sync_loop(driver, device)
  else
    device:try_update_metadata({ profile = ZONE_PROFILE })
    clear_ev_fields(device)
    device:online()
  end
end

local function info_changed(driver, device, event, args)
  if device.device_network_id == PARENT_DNI then
    cosock.spawn(function()
      sync_devices(driver, device)
    end, "rachio_prefs_sync")
  end
end

local rachio_driver = Driver("rachio-driver", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    infoChanged = info_changed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_on,
      [capabilities.switch.commands.off.NAME] = handle_off,
    },
    [capabilities.valve.ID] = {
      [capabilities.valve.commands.open.NAME] = handle_open,
      [capabilities.valve.commands.close.NAME] = handle_close,
    },
    [run_duration_cap.ID] = {
      [run_duration_cap.commands.setDuration.NAME] = handle_set_duration,
    },
    [rain_delay_cap.ID] = {
      [rain_delay_cap.commands.setHours.NAME] = handle_set_rain_delay,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
  },
})

rachio_driver:run()
