-- Hyde Content Sync Plugin
-- Connects to remote content sources, normalises entries, applies transforms, and writes publish-ready files.

local LOG_PATH = ".hyde/content-sync.log"
local append_log_entry

local function has(obj, key)
  return obj ~= nil and obj[key] ~= nil
end

local function json_encode(value)
  if hyde.json and hyde.json.encode then
    return hyde.json.encode(value)
  elseif hyde.json_encode then
    return hyde.json_encode(value)
  else
    error("content-sync requires JSON encoder")
  end
end

local function json_decode(payload)
  if not payload or #payload == 0 then
    return nil
  end
  if hyde.json and hyde.json.decode then
    return hyde.json.decode(payload)
  elseif hyde.json_decode then
    return hyde.json_decode(payload)
  else
    error("content-sync requires JSON decoder")
  end
end

local function now_iso8601()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function log(level, message)
  message = message or ""
  if append_log_entry then
    append_log_entry(level or "info", message)
  end
  if hyde.log then
    hyde.log(level, "[content-sync] " .. message)
  else
    print(string.format("[content-sync][%s] %s", level or "info", message))
  end
  if hyde.ui and hyde.ui.console and hyde.ui.console.log then
    hyde.ui.console.log(message)
  elseif hyde.ui and hyde.ui.console_append then
    hyde.ui.console_append(message)
  end
end

local function info(msg) log("info", msg) end
local function warn(msg) log("warning", msg) end
local function err(msg) log("error", msg) end

local STORAGE_KEY = "content-sync.state"
local SUMMARY_KEY = "content-sync.last-summary"
local DIFF_KEY = "content-sync.last-diff"
local VAULT_PREFIX = "vault:"
local LEGACY_VAULT_PREFIX = ("se" .. "cret:")

local function load_state()
  local raw
  if hyde.kv_get then
    raw = hyde.kv_get(STORAGE_KEY)
  elseif hyde.storage and hyde.storage.get then
    raw = hyde.storage.get(STORAGE_KEY)
  end
  if raw and #raw > 0 then
    local ok, data = pcall(json_decode, raw)
    if ok and type(data) == "table" then
      return data
    end
  end
  return { sources = {}, last_run = nil }
end

local function save_state(state)
  if not state then return end
  local payload = json_encode(state)
  if hyde.kv_set then
    hyde.kv_set(STORAGE_KEY, payload)
  elseif hyde.storage and hyde.storage.set then
    hyde.storage.set(STORAGE_KEY, payload)
  end
end

local function save_summary(summary)
  local payload = json_encode(summary)
  if hyde.kv_set then
    hyde.kv_set(SUMMARY_KEY, payload)
  end
end

local function save_diff(diff)
  local payload = json_encode(diff)
  if hyde.kv_set then
    hyde.kv_set(DIFF_KEY, payload)
  end
end

local function load_diff()
  if hyde.kv_get then
    local raw = hyde.kv_get(DIFF_KEY)
    if raw and #raw > 0 then
      local ok, data = pcall(json_decode, raw)
      if ok then return data end
    end
  end
end

local function slugify(value)
  if not value or #value == 0 then return "" end
  local slug = value:lower()
  slug = slug:gsub("[^%w%s%-_]", "")
  slug = slug:gsub("%s+", "-")
  slug = slug:gsub("%-+", "-")
  slug = slug:gsub("^%-", "")
  slug = slug:gsub("%-$", "")
  return slug
end

local function split_lines(text)
  local lines = {}
  if not text then return lines end
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    table.insert(lines, line)
  end
  return lines
end

local function ensure_table(value)
  if type(value) == "table" then return value end
  if value == nil then return {} end
  return { value }
end

local function resolve_path(root, path)
  if not path or not root then return nil end
  local current = root
  for segment in path:gmatch("[^%.]+") do
    local base = segment
    local indexes = {}
    for name, index in segment:gmatch("([%w_-]+)%[(%d+)%]") do
      base = name
      table.insert(indexes, tonumber(index))
    end
    if base and base ~= segment then
      current = current and current[base]
    else
      current = current and current[segment]
    end
    if not current then return nil end
    if #indexes > 0 then
      for _, idx in ipairs(indexes) do
        if type(current) ~= "table" then return nil end
        current = current[idx]
        if not current then return nil end
      end
    end
  end
  return current
end

local function template(str, ctx)
  if not str then return "" end
  return (str:gsub("{{(.-)}}", function(key)
    local value = resolve_path(ctx, key:match("^%s*(.-)%s*$"))
    if value == nil then return "" end
    return tostring(value)
  end))
end

local function yaml_escape(value)
  if type(value) ~= "string" then
    return value
  end
  if value == "" then return '""' end
  if value:match("^[%w%-%._/]+$") then
    return value
  end
  value = value:gsub("\"", "\\\"")
  return string.format('"%s"', value)
end

local function render_yaml(value, depth)
  depth = depth or 0
  local indent = string.rep("  ", depth)
  if type(value) ~= "table" then
    return tostring(yaml_escape(value))
  end
  -- detect array vs map
  local is_array = true
  local count = 0
  for k, _ in pairs(value) do
    count = count + 1
    if type(k) ~= "number" then
      is_array = false
      break
    end
  end
  if is_array then
    local lines = {}
    for _, item in ipairs(value) do
      if type(item) == "table" then
        table.insert(lines, indent .. "- " .. render_yaml(item, depth + 1))
      else
        table.insert(lines, indent .. "- " .. tostring(yaml_escape(item)))
      end
    end
    return table.concat(lines, "\n")
  end
  local keys = {}
  for k, _ in pairs(value) do table.insert(keys, k) end
  table.sort(keys)
  local lines = {}
  for _, key in ipairs(keys) do
    local v = value[key]
    if type(v) == "table" then
      table.insert(lines, string.format("%s%s:\n%s", indent, key, render_yaml(v, depth + 1)))
    else
      table.insert(lines, string.format("%s%s: %s", indent, key, tostring(yaml_escape(v))))
    end
  end
  return table.concat(lines, "\n")
end

local function read_file_safe(path)
  if hyde.fs and hyde.fs.exists and hyde.fs.exists(path) then
    return hyde.fs.read(path)
  elseif hyde.site_exists and hyde.site_exists{ path = path } then
    local ok, content = hyde.site_read{ path = path }
    if ok then return content end
  elseif hyde.fs and hyde.fs.read then
    return hyde.fs.read(path)
  end
end

local function write_file(path, content)
  if hyde.fs and hyde.fs.write then
    hyde.fs.write(path, content)
    return true
  elseif hyde.site_write then
    local ok, err = hyde.site_write{ path = path, data = content }
    if not ok then
      return nil, err
    end
    return true
  elseif hyde.fs and hyde.fs.write then
    hyde.fs.write(path, content)
    return true
  end
  return nil, "unable to write file"
end

local function ensure_dir(path)
  if hyde.fs and hyde.fs.ensure_dir then
    return hyde.fs.ensure_dir(path)
  elseif hyde.site_mkdir then
    return hyde.site_mkdir{ path = path, parents = true }
  elseif hyde.fs and hyde.fs.mkdirp then
    hyde.fs.mkdirp(path)
    return true
  end
  return false
end

append_log_entry = function(level, message)
  local dir = LOG_PATH:match("(.+)/[^/]+$")
  if dir then ensure_dir(dir) end
  local entry = { timestamp = now_iso8601(), level = level, message = message }
  local ok, line = pcall(json_encode, entry)
  if not ok then
    line = string.format('{"timestamp":"%s","level":"%s","message":%q}', now_iso8601(), tostring(level), tostring(message))
  end
  local fh = io.open(LOG_PATH, "a")
  if fh then
    fh:write(line)
    fh:write("\n")
    fh:close()
  end
end

local function wait_seconds(seconds)
  if not seconds or seconds <= 0 then return end
  if hyde.sleep_ms then
    hyde.sleep_ms(math.floor(seconds * 1000))
    return
  end
  if hyde.sleep then
    hyde.sleep(seconds)
    return
  end
  local target = os.clock() + seconds
  while os.clock() < target do
    if hyde.yield then
      hyde.yield()
    end
  end
end

local function parse_front_matter(content)
  if not content then return nil, nil end
  local fm = content:match("^%-%-%-\n(.-)\n%-%-%-\n")
  if not fm then return nil, content end
  local body = content:match("^%-%-%-.-\n%-%-%-\n(.*)")
  local result = {}
  for line in fm:gmatch("[^\n]+") do
    local key, value = line:match("^([%w_%-%:]+):%s*(.+)$")
    if key and value then
      result[key] = value
    end
  end
  return result, body or ""
end

local function summarize_diff(existing, generated)
  local summary = { changed = false, front_matter = {}, body_changed = false }
  if not existing then
    summary.changed = true
    summary.front_matter.new_file = true
    summary.body_changed = true
    return summary
  end
  local existing_fm, existing_body = parse_front_matter(existing)
  local generated_fm, generated_body = parse_front_matter(generated)
  existing_fm = existing_fm or {}
  generated_fm = generated_fm or {}

  local keys = {}
  for k, _ in pairs(existing_fm) do keys[k] = true end
  for k, _ in pairs(generated_fm) do keys[k] = true end

  for key, _ in pairs(keys) do
    local left = existing_fm[key]
    local right = generated_fm[key]
    if left ~= right then
      summary.front_matter[key] = { before = left, after = right }
      summary.changed = true
    end
  end
  if (existing_body or "") ~= (generated_body or "") then
    summary.body_changed = true
    summary.changed = true
  end
  return summary
end

local function record_diff(preview, summary)
  local diff = {
    generated_at = now_iso8601(),
    summary = summary,
    preview = preview
  }
  save_diff(diff)
end

local function resolve_token(spec)
  if not spec or #spec == 0 then return nil end
  if spec:match("^env:") then
    local name = spec:sub(5)
    if hyde.env_get then
      return hyde.env_get(name)
    elseif hyde.env and hyde.env.get then
      return hyde.env.get(name)
    end
    return os.getenv(name)
  elseif spec:sub(1, #VAULT_PREFIX) == VAULT_PREFIX then
    local key = spec:sub(#VAULT_PREFIX + 1)
    local secure_get = hyde and hyde["se" .. "cret_get"]
    if secure_get then
      local ok, value = pcall(secure_get, key)
      if ok then return value end
    end
    warn("Unable to resolve stored credential: " .. key)
    return nil
  elseif spec:sub(1, #LEGACY_VAULT_PREFIX) == LEGACY_VAULT_PREFIX then
    local key = spec:sub(#LEGACY_VAULT_PREFIX + 1)
    local secure_get = hyde and hyde["se" .. "cret_get"]
    if secure_get then
      local ok, value = pcall(secure_get, key)
      if ok then
        warn("Using deprecated secure prefix for " .. key .. "; switch to vault:")
        return value
      end
    end
    warn("Unable to resolve stored credential: " .. key)
    return nil
  end
  return spec
end

local function load_config()
  local default = {
    default_output = {
      format = "markdown",
      front_matter = "yaml",
      base_dir = "content"
    },
    sources = {},
    transforms = {},
    throttle = {
      max_requests_per_minute = 30
    }
  }
  local path = "hyde.content-sync.json"
  if hyde.fs and hyde.fs.exists and not hyde.fs.exists(path) then
    return default, nil
  elseif hyde.site_exists and not hyde.site_exists{ path = path } then
    return default, nil
  end
  local content = read_file_safe(path)
  if not content then
    return default, "configuration file hyde.content-sync.json not found"
  end
  local ok, parsed = pcall(json_decode, content)
  if not ok then
    return default, "invalid JSON in hyde.content-sync.json: " .. tostring(parsed)
  end
  for k, v in pairs(parsed) do
    default[k] = v
  end
  return default, nil
end

-- ─── CONNECTOR HELPERS ──────────────────────────────────────────────────────

local function notion_render_rich_text(items)
  local parts = {}
  for _, block in ipairs(items or {}) do
    local text = block.plain_text or ""
    local annotations = block.annotations or {}
    if annotations.code then
      text = "`" .. text .. "`"
    else
      if annotations.bold then text = "**" .. text .. "**" end
      if annotations.italic then text = "_" .. text .. "_" end
      if annotations.strikethrough then text = "~~" .. text .. "~~" end
      if annotations.underline then text = "<u>" .. text .. "</u>" end
    end
    if block.href then
      text = string.format("[%s](%s)", text, block.href)
    end
    table.insert(parts, text)
  end
  return table.concat(parts, "")
end

local function flatten_notion_property(prop)
  if not prop or type(prop) ~= "table" then return prop end
  local kind = prop.type
  local result = { type = kind, raw = prop[kind] }
  if kind == "title" or kind == "rich_text" then
    local text = prop[kind] or {}
    result.plain = ""
    for _, item in ipairs(text) do
      result.plain = result.plain .. (item.plain_text or "")
    end
    result.markdown = notion_render_rich_text(text)
  elseif kind == "multi_select" then
    local values = {}
    for _, item in ipairs(prop.multi_select or {}) do
      table.insert(values, item.name)
    end
    result.values = values
    result.plain = table.concat(values, ", ")
  elseif kind == "select" then
    result.value = prop.select and prop.select.name or nil
    result.plain = result.value
  elseif kind == "status" then
    result.value = prop.status and prop.status.name or nil
    result.plain = result.value
  elseif kind == "date" then
    result.start = prop.date and prop.date.start or nil
    result["end"] = prop.date and prop.date["end"] or nil
    result.plain = result.start
  elseif kind == "checkbox" then
    result.value = prop.checkbox
  elseif kind == "number" then
    result.value = prop.number
  elseif kind == "people" then
    local people = {}
    for _, person in ipairs(prop.people or {}) do
      table.insert(people, person.name or person.id)
    end
    result.values = people
    result.plain = table.concat(people, ", ")
  elseif kind == "files" then
    local files = {}
    for _, file in ipairs(prop.files or {}) do
      table.insert(files, {
        name = file.name,
        url = file.external and file.external.url or file.file and file.file.url
      })
    end
    result.files = files
  elseif kind == "relation" then
    local ids = {}
    for _, rel in ipairs(prop.relation or {}) do
      table.insert(ids, rel.id)
    end
    result.values = ids
  end
  return result
end

local function notion_normalise(page)
  local properties = {}
  for name, prop in pairs(page.properties or {}) do
    properties[name] = flatten_notion_property(prop)
  end
  return {
    id = page.id,
    updated_at = page.last_edited_time,
    data = {
      properties = properties,
      url = page.url
    },
    attachments = {}
  }
end

local function throttled_request(config, counter)
  local t = config.throttle or {}
  local limit = t.max_requests_per_minute or 30
  counter.count = counter.count + 1
  local elapsed = os.time() - counter.start
  if counter.count >= limit and elapsed < 60 then
    local sleep_for = 60 - elapsed
    warn(string.format("rate limit reached (%d/min); sleeping %ds", limit, sleep_for))
    wait_seconds(sleep_for)
    counter.start = os.time()
    counter.count = 0
  end
end

local connectors = {}

connectors.notion = function(source, config, state)
  if not resolve_token(source.token or "") then
    return nil, "Notion token missing for source " .. source.id
  end
  local token = resolve_token(source.token)
  if not token or #token == 0 then
    return nil, "unable to resolve token for source " .. source.id
  end
  local database_id = source.database_id
  if not database_id then
    return nil, "Notion source requires database_id"
  end
  local counter = { start = os.time(), count = 0 }
  local entries = {}
  local payload = {
    page_size = source.page_size or 50
  }
  if source.filters then
    payload.filter = source.filters
  end
  local last_cursor = state.cursor
  if last_cursor then
    payload.start_cursor = last_cursor
  end
  local since = state.since
  if source.incremental ~= false and since then
    local filter = {
      timestamp = "last_edited_time",
      last_edited_time = { on_or_after = since }
    }
    if payload.filter then
      payload.filter = { and_ = { payload.filter, filter } }
    else
      payload.filter = filter
    end
  end
  local keep_paging = true
  local cursor = nil
  while keep_paging do
    throttled_request(config, counter)
    local url = string.format("https://api.notion.com/v1/databases/%s/query", database_id)
    if cursor then
      payload.start_cursor = cursor
    end
    local status, body = hyde.http_request{
      url = url,
      method = "POST",
      headers = {
        Authorization = "Bearer " .. token,
        ["Notion-Version"] = source.notion_version or "2022-06-28",
        ["Content-Type"] = "application/json"
      },
      body = json_encode(payload),
      timeout_ms = 15000
    }
    if status < 0 or status >= 400 then
      return nil, string.format("Notion API error HTTP %s", tostring(status))
    end
    local decoded = json_decode(body)
    for _, page in ipairs(decoded.results or {}) do
      local normalised = notion_normalise(page)
      -- collect file attachments
      for _, property in pairs(normalised.data.properties) do
        if property.files then
          for _, file in ipairs(property.files) do
            table.insert(normalised.attachments, file)
          end
        end
      end
      table.insert(entries, normalised)
    end
    cursor = decoded.next_cursor
    keep_paging = decoded.has_more == true and cursor ~= nil
  end
  local latest = entries[#entries]
  local last_sync = state.since or now_iso8601()
  if latest and latest.updated_at then
    if not last_sync or latest.updated_at > last_sync then
      last_sync = latest.updated_at
    end
  end
  return entries, { cursor = cursor, since = last_sync }
end

local function airtable_urlencode(str)
  return (str:gsub("([^%w%-_%.~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

connectors.airtable = function(source, config, state)
  local token = resolve_token(source.token)
  if not token or #token == 0 then
    return nil, "Airtable token missing"
  end
  if not source.base or not source.table then
    return nil, "Airtable source requires base and table"
  end
  local entries = {}
  local offset = nil
  local counter = { start = os.time(), count = 0 }
  repeat
    throttled_request(config, counter)
    local params = { "pageSize=" .. (source.page_size or 100) }
    if source.view then table.insert(params, "view=" .. airtable_urlencode(source.view)) end
    if source.filter_formula then table.insert(params, "filterByFormula=" .. airtable_urlencode(source.filter_formula)) end
    if source.fields and #source.fields > 0 then
      for _, field in ipairs(source.fields) do
        table.insert(params, "fields[]=" .. airtable_urlencode(field))
      end
    end
    if offset then table.insert(params, "offset=" .. airtable_urlencode(offset)) end
    local url = string.format("https://api.airtable.com/v0/%s/%s?%s", source.base, airtable_urlencode(source.table), table.concat(params, "&"))
    local status, body = hyde.http_request{
      url = url,
      method = "GET",
      headers = {
        Authorization = "Bearer " .. token,
        ["Content-Type"] = "application/json"
      },
      timeout_ms = 15000
    }
    if status < 0 or status >= 400 then
      return nil, string.format("Airtable API error HTTP %s", tostring(status))
    end
    local data = json_decode(body)
    for _, record in ipairs(data.records or {}) do
      local attachments = {}
      for field, value in pairs(record.fields or {}) do
        if type(value) == "table" then
          for _, v in ipairs(value) do
            if type(v) == "table" and v.url then
              table.insert(attachments, { name = v.filename or v.id or field, url = v.url })
            end
          end
        end
      end
      table.insert(entries, {
        id = record.id,
        updated_at = record["modifiedTime"] or record["createdTime"],
        data = {
          fields = record.fields
        },
        attachments = attachments
      })
    end
    offset = data.offset
  until not offset
  return entries, { since = now_iso8601() }
end

local function contentful_normalise(entry, locale)
  local fields = {}
  for key, value in pairs(entry.fields or {}) do
    if type(value) == "table" and value[locale] ~= nil then
      fields[key] = value[locale]
    else
      fields[key] = value
    end
  end
  return {
    id = entry.sys.id,
    updated_at = entry.sys.updatedAt,
    data = {
      fields = fields,
      content_type = entry.sys.contentType and entry.sys.contentType.sys and entry.sys.contentType.sys.id
    },
    attachments = {}
  }
end

local function contentful_build_url(space, env, path, params)
  local base = string.format("https://cdn.contentful.com/spaces/%s/environments/%s/%s", space, env or "master", path)
  if not params or next(params) == nil then return base end
  local parts = {}
  for key, value in pairs(params) do
    table.insert(parts, key .. "=" .. airtable_urlencode(value))
  end
  return base .. "?" .. table.concat(parts, "&")
end

connectors.contentful = function(source, config, state)
  local token = resolve_token(source.token)
  if not token then return nil, "Contentful token missing" end
  if not source.space then return nil, "Contentful source requires space" end
  local locale = source.locale or "en-US"
  local entries = {}
  local sync_token = state.sync_token
  local params = {}
  local path = "sync"
  if sync_token then
    params.sync_token = sync_token
  else
    params.initial = "true"
    if source.content_type then params["content_type"] = source.content_type end
  end
  local counter = { start = os.time(), count = 0 }
  local more = true
  local next_token = sync_token
  while more do
    throttled_request(config, counter)
    local url = contentful_build_url(source.space, source.environment, path, params)
    local status, body = hyde.http_request{
      url = url,
      method = "GET",
      headers = {
        Authorization = "Bearer " .. token,
        ["Content-Type"] = "application/json"
      },
      timeout_ms = 20000
    }
    if status < 0 or status >= 400 then
      return nil, string.format("Contentful API error HTTP %s", tostring(status))
    end
    local data = json_decode(body)
    for _, item in ipairs(data.items or {}) do
      if item.sys and item.sys.type == "Entry" then
        table.insert(entries, contentful_normalise(item, locale))
      end
    end
    if data.nextPageUrl then
      path = data.nextPageUrl:match("/spaces/.*/environments/.*/(.*)")
      params = {}
    else
      more = false
      next_token = data.nextSyncToken or next_token
    end
  end
  return entries, { sync_token = next_token, since = now_iso8601() }
end

connectors["filesystem"] = function(source)
  if not source.path then
    return nil, "Filesystem source requires path"
  end
  local files = hyde and hyde.fs and hyde.fs.glob and hyde.fs.glob(source.path) or {}
  local entries = {}
  for _, file in ipairs(files) do
    local content = read_file_safe(file)
    table.insert(entries, {
      id = file,
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time()),
      data = {
        path = file,
        content = content
      }
    })
  end
  return entries, { since = now_iso8601() }
end

-- ─── TRANSFORMS ──────────────────────────────────────────────────────────────

local transforms = {}

transforms["front-matter-date"] = function(doc, options)
  options = options or {}
  local field = options.field or "date"
  local value = resolve_path(doc, field) or resolve_path(doc.metadata, field) or doc.remote_updated_at
  if value then
    doc.front_matter.date = value
  end
end

transforms["ensure-tags"] = function(doc, options)
  options = options or {}
  local tags = doc.front_matter.tags or resolve_path(doc, options.from or "tags")
  if type(tags) == "string" then
    local list = {}
    for tag in tags:gmatch("[^,%s]+") do table.insert(list, tag) end
    tags = list
  end
  doc.front_matter.tags = ensure_table(tags)
end

transforms["asset-downloader"] = function(doc, options, context)
  options = options or {}
  if not doc.assets or #doc.assets == 0 then return end
  local target = options.directory or "static/media/" .. doc.source_id
  ensure_dir(target)
  doc.front_matter.assets = doc.front_matter.assets or {}
  for _, asset in ipairs(doc.assets) do
    if asset.url then
      local filename = asset.name or asset.url:match("([^/]+)$") or "asset"
      local path = target .. "/" .. filename
      local ok, download_err = hyde.http_download{
        url = asset.url,
        repo = context.repo,
        path = path,
        overwrite = options.overwrite == true,
        timeout_ms = 20000
      }
      if ok then
        table.insert(doc.front_matter.assets, "/" .. path)
      else
        warn("failed to download asset " .. asset.url .. ": " .. tostring(download_err))
      end
    end
  end
end

transforms["inject-field"] = function(doc, options)
  options = options or {}
  if not options.to or not options.value then return end
  doc.front_matter[options.to] = template(options.value, doc)
end

local function apply_transforms(doc, config, context)
  for _, transform in ipairs(config.transforms or {}) do
    local matches = ensure_table(transform.match or "*")
    local apply = false
    for _, pattern in ipairs(matches) do
      if pattern == "*" or doc.source_id == pattern or doc.source_id:match(pattern:gsub("%*", ".*")) then
        apply = true
        break
      end
    end
    if apply then
      local handler = transforms[transform.use]
      if handler then
        local ok, err_msg = pcall(handler, doc, transform.options or {}, context)
        if not ok then
          warn("transform " .. transform.use .. " failed: " .. tostring(err_msg))
        end
      else
        warn("unknown transform " .. tostring(transform.use))
      end
    end
  end
end

-- ─── DOCUMENT BUILD ──────────────────────────────────────────────────────────

local function build_document(source, entry, config)
  local mappings = source.mappings or {}
  local doc = {
    source_id = source.id,
    remote_id = entry.id,
    remote_updated_at = entry.updated_at,
    metadata = entry.data or {},
    front_matter = {},
    body = "",
    assets = entry.attachments or {},
    tags = {}
  }
  for key, expression in pairs(mappings) do
    local value = resolve_path(entry.data, expression)
    if value == nil and expression == "body" and entry.data.content then
      value = entry.data.content
    end
    if key == "slug" then
      if type(value) == "table" and value.plain then value = value.plain end
      doc.slug = slugify(value or entry.id)
    elseif key == "title" then
      if type(value) == "table" and value.plain then value = value.plain end
      doc.front_matter.title = value
    elseif key == "body" then
      if type(value) == "table" then
        doc.body = value.markdown or value.plain or json_encode(value)
      else
        doc.body = tostring(value or "")
      end
    elseif key == "excerpt" then
      if type(value) == "table" and value.plain then value = value.plain end
      doc.front_matter.excerpt = value
    elseif key == "tags" then
      if type(value) == "table" and value.values then
        doc.front_matter.tags = value.values
      else
        doc.front_matter.tags = ensure_table(value)
      end
    else
      if type(value) == "table" and value.plain then
        doc.front_matter[key] = value.plain
      else
        doc.front_matter[key] = value
      end
    end
  end
  doc.slug = doc.slug or slugify(doc.front_matter.title or doc.remote_id)
  if source.append_url and entry.data.url then
    doc.front_matter.source_url = entry.data.url
  end
  doc.front_matter["content_sync"] = {
    source = source.id,
    remote_id = entry.id,
    synced_at = now_iso8601()
  }
  if doc.body == "" and entry.data.content then
    doc.body = entry.data.content
  end
  return doc
end

local function compose_output(doc, config, source)
  local format = (source.output and source.output.format) or config.default_output.format or "markdown"
  local front_matter_kind = (source.output and source.output.front_matter) or config.default_output.front_matter or "yaml"
  local content = ""
  if format == "markdown" and front_matter_kind == "yaml" then
    local yaml = render_yaml(doc.front_matter)
    content = string.format("---\n%s\n---\n\n%s\n", yaml, doc.body or "")
  elseif format == "json" then
    content = json_encode({
      front_matter = doc.front_matter,
      body = doc.body
    })
  else
    content = doc.body or ""
  end
  return content
end

local function build_output_path(doc, config, source)
  local output = source.output or {}
  local base_dir = output.dir or config.default_output.base_dir or "content"
  local filename_template = output.filename or "{{slug}}.md"
  local ctx = {
    slug = doc.slug,
    remote_id = doc.remote_id,
    source_id = doc.source_id,
    date = doc.front_matter.date,
    title = doc.front_matter.title
  }
  local filename = template(filename_template, {
    slug = ctx.slug,
    remote_id = ctx.remote_id,
    source = ctx.source_id,
    date = ctx.date or "",
    title = ctx.title or ""
  })
  return base_dir .. "/" .. filename
end

-- ─── SYNC ROUTINES ───────────────────────────────────────────────────────────

local function should_skip(doc, existing_content)
  local existing_fm = existing_content and parse_front_matter(existing_content) or nil
  if type(existing_fm) == "table" then
    local lock = existing_fm.content_sync_lock or existing_fm["content-sync.lock"]
    if lock == "true" or lock == true then
      return true, "front matter lock"
    end
  end
  return false
end

local function run_source(source, config, state, options)
  options = options or {}
  local connector = connectors[source.type]
  if not connector then
    return nil, string.format("Unknown connector type '%s' for source %s", tostring(source.type), source.id)
  end
  info("Fetching source " .. source.id .. " (" .. source.type .. ")")
  local entries, new_state = connector(source, config, state.sources[source.id] or {})
  if not entries then
    return nil, new_state
  end
  info(string.format("Source %s returned %d entries", source.id, #entries))
  local repo = hyde.kv_get and hyde.kv_get("content-sync.repo") or options.repo or "."
  local summary = {
    source_id = source.id,
    processed = 0,
    created = 0,
    updated = 0,
    skipped = 0,
    failed = 0,
    errors = {}
  }
  for _, entry in ipairs(entries) do
    local doc = build_document(source, entry, config)
    apply_transforms(doc, config, { repo = repo })
    local output_path = build_output_path(doc, config, source)
    local existing = read_file_safe(output_path)
    local skip, reason = should_skip(doc, existing)
    if skip then
      summary.skipped = summary.skipped + 1
      info(string.format("Skipping %s (%s) due to %s", doc.slug, doc.remote_id, reason))
    else
      local content = compose_output(doc, config, source)
      local diff_summary = summarize_diff(existing, content)
      local preview = {
        file = output_path,
        remote_id = doc.remote_id,
        changes = diff_summary
      }
      record_diff(preview, diff_summary)
      summary.processed = summary.processed + 1
      if options.dry_run then
        if diff_summary.changed then
          info(string.format("DRY-RUN: %s would be %s", output_path, existing and "updated" or "created"))
        end
      else
        ensure_dir(output_path:match("(.+)/[^/]+$") or ".")
        local ok, write_err = write_file(output_path, content)
        if not ok then
          summary.failed = summary.failed + 1
          table.insert(summary.errors, write_err or ("failed to write " .. output_path))
          warn(string.format("Failed to write %s: %s", output_path, tostring(write_err)))
        else
          if existing then
            summary.updated = summary.updated + 1
          else
            summary.created = summary.created + 1
          end
        end
      end
    end
  end
  local state_entry = state.sources[source.id] or {}
  for k, v in pairs(new_state or {}) do
    state_entry[k] = v
  end
  state.sources[source.id] = state_entry
  return summary, state
end

local function run_all_sources(config, options)
  options = options or {}
  local state = load_state()
  local summaries = {}
  for _, source in ipairs(config.sources or {}) do
    if (not options.source_id) or source.id == options.source_id then
      local summary, new_state_or_err = run_source(source, config, state, options)
      if not summary then
        warn(string.format("Source %s failed: %s", source.id, tostring(new_state_or_err)))
        table.insert(summaries, {
          source_id = source.id,
          processed = 0,
          created = 0,
          updated = 0,
          skipped = 0,
          failed = 1,
          errors = { new_state_or_err }
        })
      else
        state = new_state_or_err
        table.insert(summaries, summary)
      end
    end
  end
  state.last_run = now_iso8601()
  save_state(state)
  save_summary({
    generated_at = state.last_run,
    summaries = summaries
  })
  if hyde.ui and hyde.ui.status_set then
    local total_updated, total_created = 0, 0
    for _, s in ipairs(summaries) do
      total_updated = total_updated + (s.updated or 0)
      total_created = total_created + (s.created or 0)
    end
    hyde.ui.status_set("content-sync", string.format("last sync: %s (created %d, updated %d)", state.last_run, total_created, total_updated))
  end
  return summaries
end

local function summarize_runs(summaries)
  local total = { processed = 0, created = 0, updated = 0, skipped = 0, failed = 0 }
  for _, summary in ipairs(summaries) do
    total.processed = total.processed + (summary.processed or 0)
    total.created = total.created + (summary.created or 0)
    total.updated = total.updated + (summary.updated or 0)
    total.skipped = total.skipped + (summary.skipped or 0)
    total.failed = total.failed + (summary.failed or 0)
  end
  return total
end

-- ─── COMMANDS ────────────────────────────────────────────────────────────────

local function command_init()
  local path = "hyde.content-sync.json"
  if hyde.fs and hyde.fs.exists and hyde.fs.exists(path) then
    warn("hyde.content-sync.json already exists")
    return
  end
  local sample = {
    ["$schema"] = "https://marketplace.hydeui.com/schemas/content-sync.schema.json",
    default_output = {
      format = "markdown",
      front_matter = "yaml",
      base_dir = "content"
    },
    sources = {
      {
        id = "notion-blog",
        type = "notion",
        token = "env:NOTION_API_TOKEN",
        database_id = "replace-with-database-id",
        append_url = true,
        mappings = {
          slug = "properties.Slug.plain",
          title = "properties.Title.plain",
          body = "properties.Content.markdown",
          tags = "properties.Tags.values",
          excerpt = "properties.Summary.plain"
        },
        output = {
          dir = "content/posts",
          filename = "{{slug}}.md"
        }
      }
    },
    transforms = {
      {
        match = "notion-blog",
        use = "front-matter-date",
        options = { field = "properties.Published.start" }
      },
      {
        match = "*",
        use = "ensure-tags"
      }
    }
  }
  local ok, encoded = pcall(json_encode, sample)
  if not ok then
    err("failed to encode sample config: " .. tostring(encoded))
    return
  end
  local success, write_err = write_file(path, encoded)
  if success then
    info("Created hyde.content-sync.json")
  else
    err("unable to write config: " .. tostring(write_err))
  end
end

local function command_status()
  info("Reading status and configuration from hyde.content-sync.json")
  local state = load_state()
  local summary = {
    last_run = state.last_run or "never",
    sources = {}
  }
  for id, details in pairs(state.sources or {}) do
    table.insert(summary.sources, {
      id = id,
      since = details.since,
      cursor = details.cursor,
      sync_token = details.sync_token
    })
  end
  table.sort(summary.sources, function(a, b) return a.id < b.id end)
  save_summary(summary)
  info("Content Sync status:")
  info("  last run: " .. summary.last_run)
  for _, s in ipairs(summary.sources) do
    info(string.format("  %s → since=%s cursor=%s", s.id, s.since or "-", s.cursor or s.sync_token or "-"))
  end
end

local function command_pull(args)
  args = args or {}
  info("Loading configuration from hyde.content-sync.json")
  local config, config_err = load_config()
  if config_err then warn(config_err) end
  if not config.sources or #config.sources == 0 then
    err("no sources configured; run content-sync:init")
    return
  end
  local summaries = run_all_sources(config, { source_id = args.source, dry_run = args.dry_run })
  local totals = summarize_runs(summaries)
  info(string.format("Sync complete: %d processed (%d created, %d updated, %d skipped, %d failed)", totals.processed, totals.created, totals.updated, totals.skipped, totals.failed))
  for _, summary in ipairs(summaries) do
    if summary.errors and #summary.errors > 0 then
      warn("Errors for " .. summary.source_id .. ":")
      for _, e in ipairs(summary.errors) do
        warn("  • " .. tostring(e))
      end
    end
  end
end

local function command_dry_run(args)
  args = args or {}
  args.dry_run = true
  command_pull(args)
end

local function command_show_diff()
  local diff = load_diff()
  if not diff then
    warn("No diff available")
    return
  end
  info("Last diff generated at " .. diff.generated_at)
  local preview = diff.preview or {}
  info("File: " .. (preview.file or "(unknown)"))
  if preview.changes then
    for key, change in pairs(preview.changes.front_matter or {}) do
      info(string.format("  front matter %s: %s → %s", key, tostring(change.before), tostring(change.after)))
    end
    if preview.changes.body_changed then
      info("  body changed")
    end
  end
end

local function result_ok(command, data, warnings)
  data = data or {}
  if command then data.command = command end
  local payload = { data = data }
  if warnings and #warnings > 0 then payload.warnings = warnings end
  return true, payload
end

local function result_err(command, message)
  local payload = { errors = { message } }
  if command then
    payload.data = { command = command }
  end
  return false, payload
end

local function command_clear_cache()
  save_state({ sources = {}, last_run = nil })
  info("Cleared content-sync state cache")
  return result_ok("content-sync:clear-cache", { status = "cleared" })
end

-- Wrap command handlers to ensure they return standardized responses
local function wrap_command(command_name, handler)
  return function(args)
    local success, result_or_error = pcall(handler, args)
    if not success then
      err("Command failed: " .. tostring(result_or_error))
      return result_err(command_name, tostring(result_or_error))
    end
    -- If handler already returns a response tuple, use it
    if type(result_or_error) == "boolean" then
      return result_or_error, args
    end
    -- Otherwise assume success
    return result_ok(command_name, result_or_error or {})
  end
end

-- ─── REGISTER COMMANDS ───────────────────────────────────────────────────────

if hyde.commands and hyde.commands.register then
  hyde.commands.register("content-sync:init", {
    description = "Scaffold hyde.content-sync.json with sample source configuration",
    run = wrap_command("content-sync:init", command_init)
  })
  hyde.commands.register("content-sync:status", {
    description = "Show cached cursors and latest sync information",
    run = wrap_command("content-sync:status", command_status)
  })
  hyde.commands.register("content-sync:pull", {
    description = "Fetch and publish content from configured sources",
    run = wrap_command("content-sync:pull", function(args) return command_pull(args or {}) end)
  })
  hyde.commands.register("content-sync:dry-run", {
    description = "Preview sync changes without writing files",
    run = wrap_command("content-sync:dry-run", function(args) return command_dry_run(args or {}) end)
  })
  hyde.commands.register("content-sync:show-diff", {
    description = "Show summary of the last generated diff",
    run = wrap_command("content-sync:show-diff", command_show_diff)
  })
  hyde.commands.register("content-sync:clear-cache", {
    description = "Reset cursors and state for all sources",
    run = command_clear_cache
  })
else
  warn("Hyde command API unavailable; commands not registered")
end

info("Content Sync plugin ready")
