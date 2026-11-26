-- pillowfort.lua - ArchiveTeam grab script for Pillowfort (pillowfort.social)
-- Skeleton based on weebly-grab / sinavideo-grab.
-- Lines marked TODO need real responses from the site before they can be trusted.

local urlparse = require("socket.url")
local https = require("ssl.https")
local cjson = require("cjson")
local utf8 = require("utf8")
local html_entities = require("htmlEntities")

local item_dir = os.getenv("item_dir")
local warc_file_base = os.getenv("warc_file_base")
local local_test = os.getenv("PF_LOCAL_TEST") ~= nil

local item_type = nil
local item_name = nil
local item_value = nil

local url_count = 0
local tries = 0
local downloaded = {}
local addedtolist = {}
local abortgrab = false
local killgrab = false
local logged_response = false
local status_code = 0

local discovered_outlinks = {}
local discovered_items = {}
local bad_items = {}
local ids = {}

local retry_url = false
local context = {}

local SITE = "https://www.pillowfort.social"
local MAX_PAGES = 1000

-- Seen in post JSON, comments, likes and reblogs (2026-11-26).
local USER_KEYS = {
  ["username"]=true,
}
-- Numeric keys pointing at other posts.
local POST_ID_KEYS = {
  ["original_post_id"]=true,
  ["reblogged_from_post_id"]=true,
  ["liked_via_reblog_id"]=true,
}
-- Numeric keys pointing at communities. TODO: community page URL format.
local COMMUNITY_ID_KEYS = {
  ["community_id"]=true,
  ["comm_id"]=true,
}

local item_patterns = {
  ["^https?://www%.pillowfort%.social/posts/([0-9]+)$"]="post",
  ["^https?://pillowfort%.social/posts/([0-9]+)$"]="post",
}

abort_item = function(item)
  abortgrab = true
  if not item then
    item = item_name
  end
  if not bad_items[item] then
    io.stdout:write("Aborting item " .. item .. ".\n")
    io.stdout:flush()
    bad_items[item] = true
  end
end

kill_grab = function(item)
  io.stdout:write("Aborting crawling.\n")
  io.stdout:flush()
  killgrab = true
end

read_file = function(file)
  if file then
    local f = assert(io.open(file, "rb"))
    local body = f:read("*all")
    f:close()
    return body
  else
    return ""
  end
end

processed = function(url)
  if downloaded[url] or addedtolist[url] then
    return true
  end
  return false
end

discover_item = function(target, item)
  if item ~= item_name and not target[item] then
    target[item] = true
    return true
  end
  return false
end

percent_encode_url = function(newurl)
  return string.gsub(newurl, "(.)", function(c)
    local b = string.byte(c)
    if b < 32 or b > 126 then
      return string.format("%%%02X", b)
    end
    return c
  end)
end

find_item = function(url)
  for pattern, type_ in pairs(item_patterns) do
    local value = string.match(url, pattern)
    if value then
      return {
        ["value"]=urlparse.unescape(value),
        ["type"]=type_
      }
    end
  end
end

set_item = function(url)
  local found = find_item(url)
  if found then
    local new_item_name = found["type"] .. ":" .. found["value"]
    if new_item_name ~= item_name then
      ids = {}
      context = {
        ["media"]={},
        ["last_page"]={}
      }
      item_type = found["type"]
      item_value = found["value"]
      ids[item_value] = true
      abortgrab = false
      tries = 0
      retry_url = false
      item_name = new_item_name
      print("Archiving item " .. item_name)
    end
  end
end

is_pillowfort_host = function(host)
  return host == "pillowfort.social" or host == "www.pillowfort.social"
end

is_media_host = function(host)
  -- Seen so far: img3.pillowfort.social.
  -- TODO: add the host behind b2_lg_url / b2_sm_url once a non-null one is seen.
  if string.match(host, "^img[0-9]*%.pillowfort%.social$") then
    return true
  end
  return false
end

allowed = function(url)
  local lower = string.lower(url)
  if not string.match(lower, "^https?://") then
    return false
  end
  if ids[lower] or context["media"][lower] then
    return true
  end

  local host = string.match(lower, "^https?://([^/:%?#]+)")
  if not host then
    return false
  end

  if is_media_host(host) then
    return true
  end

  if not is_pillowfort_host(host) then
    discover_item(discovered_outlinks, string.match(percent_encode_url(url), "^([^%s]+)"))
    return false
  end

  local path = string.match(lower, "^https?://[^/]+(/.*)$") or "/"

  -- Never touch account / action pages.
  for _, pattern in ipairs({
    "^/users/",
    "^/sign",
    "^/log",
    "^/password",
    "^/settings",
    "^/notifications",
    "^/messages",
    "^/search",
    "^/drafts",
    "^/queue",
    "^/avatars/",
    "/edit$",
    "/new$",
    "/comment$",
    "/report",
  }) do
    if string.match(path, pattern) then
      return false
    end
  end

  local found = find_item(url)
  if found then
    if ids[found["value"]] then
      return true
    end
    discover_item(discovered_items, found["type"] .. ":" .. found["value"])
    return false
  end

  -- Sub-resources of the current post (json, comments, likes, reblogs).
  local post_id = string.match(path, "^/posts/([0-9]+)/")
  if post_id then
    return ids[post_id] == true
  end

  -- Shared static files: avatar frames, site CSS/JS.
  -- (Avatar images themselves live on img3.pillowfort.social.)
  if string.match(path, "^/assets/")
    or string.match(path, "^/packs/") then
    return true
  end

  return false
end

wget.callbacks.download_child_p = function(urlpos, parent, depth, start_url_parsed, iri, verdict, reason)
  return false
end

decode_codepoint = function(newurl)
  newurl = string.gsub(
    newurl, "\\[uU]([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])",
    function(s)
      return utf8.char(tonumber(s, 16))
    end
  )
  return newurl
end

local function non_empty_list(data)
  return type(data) == "table" and #data > 0
end

local function count_or_one(value)
  -- Missing or null counts mean "unknown", so still fetch page 1.
  return tonumber(value) or 1
end

wget.callbacks.get_urls = function(file, url, is_css, iri)
  local urls = {}

  downloaded[url] = true

  if abortgrab then
    return {}
  end

  local function fix_case(newurl)
    if not string.match(newurl, "^https?://[^/]") then
      return newurl
    end
    if string.match(newurl, "^https?://[^/]+$") then
      newurl = newurl .. "/"
    end
    local a, b = string.match(newurl, "^(https?://[^/]+/)(.*)$")
    return string.lower(a) .. b
  end

  local function check(newurl, headers)
    if not newurl then
      newurl = ""
    end
    newurl = html_entities.decode(decode_codepoint(newurl))
    newurl = string.gsub(newurl, "\\/", "/")
    newurl = string.match(newurl, "^%s*(.-)%s*$")
    newurl = fix_case(newurl)
    if not string.match(newurl, "^https?://") or string.match(newurl, "[%s\\]") then
      return nil
    end
    local url = string.match(newurl, "^([^#]+)")
    local url_ = url
    while string.match(url_, "&amp;") do
      url_ = string.gsub(url_, "&amp;", "&")
    end
    if not processed(url_) and allowed(url_) then
      table.insert(urls, {
        url=url_,
        headers=headers or {}
      })
      addedtolist[url_] = true
      addedtolist[url] = true
      return true
    end
  end

  local function check_media(newurl)
    if type(newurl) ~= "string" then
      return nil
    end
    newurl = string.match(newurl, "^([^#]+)")
    if not newurl then
      return nil
    end
    context["media"][string.lower(newurl)] = true
    check(newurl)
  end

  local function checknewurl(newurl)
    if not newurl then
      newurl = ""
    end
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^https?:////") then
      check(string.gsub(newurl, ":////", "://"))
    elseif string.match(newurl, "^https?://") then
      check(newurl)
    elseif string.match(newurl, "^https?:\\/\\?/") then
      check(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^\\/\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^//") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^\\/") then
      checknewurl(string.gsub(newurl, "\\", ""))
    elseif string.match(newurl, "^/") then
      check(urlparse.absolute(url, newurl))
    elseif string.match(newurl, "^%./") then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function checknewshorturl(newurl)
    newurl = decode_codepoint(newurl)
    if string.match(newurl, "['\"><]") then
      return nil
    end
    if string.match(newurl, "^%?") then
      check(urlparse.absolute(url, newurl))
    elseif not (
      string.match(newurl, "^https?:\\?/\\?//?/?")
      or string.match(newurl, "^[/\\]")
      or string.match(newurl, "^%./")
      or string.match(newurl, "^[jJ]ava[sS]cript:")
      or string.match(newurl, "^[mM]ail[tT]o:")
      or string.match(newurl, "^data:")
      or string.match(newurl, "^#")
      or string.match(newurl, "^%${")
    ) then
      check(urlparse.absolute(url, newurl))
    end
  end

  local function scan_html(s)
    for newurl in string.gmatch(string.gsub(s, "&[qQ][uU][oO][tT];", '"'), '([^"]+)') do
      checknewurl(newurl)
    end
    for newurl in string.gmatch(string.gsub(s, "&#039;", "'"), "([^']+)") do
      checknewurl(newurl)
    end
    for newurl in string.gmatch(s, "[^%-]href='([^']+)'") do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(s, '[^%-]href="([^"]+)"') do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(s, "[^%-]src='([^']+)'") do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(s, '[^%-]src="([^"]+)"') do
      checknewshorturl(newurl)
    end
    for newurl in string.gmatch(s, ":%s*url%(([^%)]+)%)") do
      checknewurl(string.match(newurl, "^[\"']?(.-)[\"']?$"))
    end
  end

  local function scan_json(data)
    if type(data) ~= "table" then
      return nil
    end
    for k, v in pairs(data) do
      if type(v) == "table" then
        scan_json(v)
      elseif type(v) == "string" and v ~= "" then
        if USER_KEYS[k] then
          discover_item(discovered_items, "user:" .. v)
        end
        if k == "url" or string.match(tostring(k), "image") or string.match(tostring(k), "_url$") then
          if string.match(v, "^https?://") then
            check_media(v)
          elseif string.match(v, "^/[^/]") then
            check_media(SITE .. v)
          end
        elseif string.match(v, "^https?://") then
          check(v)
        end
        if string.find(v, "<", 1, true) then
          scan_html(v)
        end
      elseif type(v) == "number" then
        if POST_ID_KEYS[k] then
          discover_item(discovered_items, "post:" .. string.format("%d", v))
        end
        if COMMUNITY_ID_KEYS[k] then
          discover_item(discovered_items, "community:" .. string.format("%d", v))
        end
      end
    end
  end

  local function next_page(param, body)
    local n = tonumber(string.match(url, "[%?&]" .. param .. "=([0-9]+)"))
    if not n or n >= MAX_PAGES then
      return nil
    end
    local base = string.gsub(url, "([%?&]" .. param .. "=)[0-9]+", "%1")
    if context["last_page"][base] == body then
      io.stdout:write("Page " .. tostring(n) .. " is identical to the previous one, stopping.\n")
      io.stdout:flush()
      return nil
    end
    context["last_page"][base] = body
    check(base .. tostring(n + 1))
  end

  local lower = string.lower(url)
  local host = string.match(lower, "^https?://([^/:%?#]+)") or ""
  if status_code ~= 200
    or context["media"][lower]
    or is_media_host(host) then
    return urls
  end

  -- Don't mine the site JavaScript for URLs: it is full of editor/CDN junk.
  if string.match(lower, "%.js$") or string.match(lower, "%.js%?") then
    return urls
  end

  local body = read_file(file)
  local json = nil
  if string.match(body, "^%s*[%[{]") then
    local ok, decoded = pcall(cjson.decode, body)
    if ok then
      json = decoded
    end
  end

  -- Post JSON: queue comments, likes and reblogs (page 1).
  local json_post_id = string.match(url, "^https?://[^/]+/posts/([0-9]+)/json/?$")
  -- Skip lists the post JSON says are empty.
  if json_post_id and type(json) == "table" then
    if count_or_one(json["comments_count"]) > 0 then
      check(SITE .. "/posts/" .. json_post_id .. "/comments?pageNum=1")
    end
    if count_or_one(json["likes_count"]) > 0 then
      check(SITE .. "/posts/" .. json_post_id .. "/likes?p=1")
    end
    if count_or_one(json["reblogs_count"]) > 0 then
      check(SITE .. "/posts/" .. json_post_id .. "/reblogs?p=1")
    end
  end

  -- Pagination. Formats seen 2026-11-26:
  --   comments?pageNum=N -> {"comments":[...],"total_count":N}  (empty list at the end)
  --   likes?p=N          -> {"likes_batch":[...],"total_likes":N} (null at the end)
  --   reblogs?p=N        -> {"reblog_batch":[...],"total_reblogs":N}
  if type(json) == "table" then
    if string.match(url, "^https?://[^/]+/posts/[0-9]+/comments%?") then
      if non_empty_list(json["comments"]) then
        next_page("pageNum", body)
      end
    elseif string.match(url, "^https?://[^/]+/posts/[0-9]+/likes%?") then
      if non_empty_list(json["likes_batch"]) then
        next_page("p", body)
      end
    elseif string.match(url, "^https?://[^/]+/posts/[0-9]+/reblogs%?") then
      if non_empty_list(json["reblog_batch"]) then
        next_page("p", body)
      end
    end
  end

  if json then
    scan_json(json)
  else
    scan_html(body)
  end

  return urls
end

wget.callbacks.write_to_warc = function(url, http_stat)
  status_code = http_stat["statcode"]
  set_item(url["url"])

  url_count = url_count + 1
  io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
  io.stdout:flush()
  logged_response = true

  if not item_name then
    error("No item name found.")
  end

  local lower = string.lower(url["url"])
  local host = string.match(lower, "^https?://([^/:%?#]+)") or ""
  local is_post_main = string.match(lower, "^https?://[^/]+/posts/[0-9]+$")
    or string.match(lower, "^https?://[^/]+/posts/[0-9]+/json/?$")
  local is_media = context["media"][lower] or is_media_host(host)

  if status_code == 200 then
    if string.match(lower, "^https?://[^/]+/posts/[0-9]+$")
      and string.find(read_file(http_stat["local_file"]), "<title>Wrong Permission</title>", 1, true) then
      -- Private posts: 200 "Wrong Permission" page, and /json/ gives 404.
      io.stdout:write("Private post (privacy settings), keeping record.\n")
      io.stdout:flush()
    end
    if string.match(lower, "^https?://[^/]+/posts/[0-9]+/json/?$")
      or string.match(lower, "^https?://[^/]+/posts/[0-9]+/comments%?")
      or string.match(lower, "^https?://[^/]+/posts/[0-9]+/likes%?")
      or string.match(lower, "^https?://[^/]+/posts/[0-9]+/reblogs%?") then
      local ok, decoded = pcall(cjson.decode, read_file(http_stat["local_file"]))
      if not ok or type(decoded) ~= "table" then
        io.stdout:write("JSON did not parse, retrying.\n")
        io.stdout:flush()
        retry_url = true
        return false
      end
    end
  elseif status_code >= 300 and status_code <= 399 then
    local newloc = http_stat["newloc"] or ""
    if string.match(string.lower(newloc), "sign_in") then
      io.stdout:write("TODO: redirected to login - private/hidden post?\n")
      io.stdout:flush()
    end
  elseif (status_code == 404 or status_code == 410) and (is_post_main or is_media) then
    io.stdout:write("Gone (" .. status_code .. "), keeping record.\n")
    io.stdout:flush()
  elseif status_code == 422
    and is_post_main
    and string.find(read_file(http_stat["local_file"]), "<title>(404)</title>", 1, true) then
    -- Pillowfort answers missing/deleted posts with 422 + a "(404)" page.
    io.stdout:write("Post does not exist (422 + 404 page), keeping record.\n")
    io.stdout:flush()
  elseif status_code == 403 and is_post_main then
    io.stdout:write("TODO: 403 on post - private? Keeping record.\n")
    io.stdout:flush()
  else
    retry_url = true
    return false
  end

  if abortgrab then
    print("Not writing to WARC.")
    return false
  end
  retry_url = false
  tries = 0
  return true
end

wget.callbacks.httploop_result = function(url, err, http_stat)
  status_code = http_stat["statcode"]

  if not logged_response then
    url_count = url_count + 1
    io.stdout:write(url_count .. "=" .. status_code .. " " .. url["url"] .. " \n")
    io.stdout:flush()
  end
  logged_response = false

  if killgrab then
    return wget.actions.ABORT
  end

  set_item(url["url"])
  if not item_name then
    error("No item name found.")
  end

  if abortgrab then
    abort_item()
    return wget.actions.EXIT
  end

  local newloc = nil
  if status_code >= 300 and status_code <= 399 and not retry_url then
    if http_stat["newloc"] then
      newloc = urlparse.absolute(url["url"], http_stat["newloc"])
    end
    if not newloc then
      retry_url = true
    elseif processed(newloc) or not allowed(newloc) then
      tries = 0
      return wget.actions.EXIT
    end
  end

  if status_code == 0 or retry_url then
    io.stdout:write("Server returned bad response. ")
    io.stdout:flush()
    tries = tries + 1
    local maxtries = 5
    if status_code == 429 then
      maxtries = 8
    end
    if tries > maxtries then
      io.stdout:write(" Skipping.\n")
      io.stdout:flush()
      tries = 0
      abort_item()
      return wget.actions.EXIT
    end
    local sleep_time = math.random(
      math.floor(math.pow(2, tries - 0.5)),
      math.floor(math.pow(2, tries))
    )
    if status_code == 429 then
      sleep_time = sleep_time + 30
    end
    io.stdout:write("Sleeping " .. sleep_time .. " seconds.\n")
    io.stdout:flush()
    os.execute("sleep " .. sleep_time)
    return wget.actions.CONTINUE
  else
    downloaded[url["url"]] = true
  end

  tries = 0
  return wget.actions.NOTHING
end

wget.callbacks.finish = function(start_time, end_time, wall_time, numurls, total_downloaded_bytes, total_download_time)
  local function submit_backfeed(items, key)
    local tries = 0
    local maxtries = 5
    while tries < maxtries do
      if killgrab then
        return false
      end
      local body, code, headers, status = https.request(
        "https://legacy-api.arpa.li/backfeed/legacy/" .. key,
        items .. "\0"
      )
      if code == 200 and body ~= nil and cjson.decode(body)["status_code"] == 200 then
        io.stdout:write(string.match(body, "^(.-)%s*$") .. "\n")
        io.stdout:flush()
        return nil
      end
      io.stdout:write("Failed to submit discovered URLs." .. tostring(code) .. tostring(body) .. "\n")
      io.stdout:flush()
      os.execute("sleep " .. math.floor(math.pow(2, tries)))
      tries = tries + 1
    end
    kill_grab()
    error()
  end

  local file = io.open(item_dir .. "/" .. warc_file_base .. "_bad-items.txt", "w")
  for url, _ in pairs(bad_items) do
    file:write(url .. "\n")
  end
  file:close()

  -- Local test: write discoveries to files instead of sending them anywhere.
  if local_test then
    for name, data in pairs({
      ["discovered-items"]=discovered_items,
      ["discovered-outlinks"]=discovered_outlinks
    }) do
      local f = io.open(item_dir .. "/" .. warc_file_base .. "_" .. name .. ".txt", "w")
      local count = 0
      for item, _ in pairs(data) do
        f:write(item .. "\n")
        count = count + 1
      end
      f:close()
      print("Wrote " .. count .. " " .. name .. " (local test, no backfeed).")
    end
    return nil
  end

  -- TODO: backfeed keys come from ArchiveTeam admins.
  for key, data in pairs({
    ["pillowfort-TODO"]=discovered_items,
    ["urls-TODO"]=discovered_outlinks
  }) do
    if string.match(key, "TODO") then
      error("Backfeed key not set. Run with PF_LOCAL_TEST=1 for local tests.")
    end
    print("queuing for", string.match(key, "^(.+)%-"))
    local items = nil
    local count = 0
    for item, _ in pairs(data) do
      print("found item", item)
      if items == nil then
        items = item
      else
        items = items .. "\0" .. item
      end
      count = count + 1
      if count == 1000 then
        submit_backfeed(items, key)
        items = nil
        count = 0
      end
    end
    if items ~= nil then
      submit_backfeed(items, key)
    end
  end
end

wget.callbacks.before_exit = function(exit_status, exit_status_string)
  if killgrab then
    return wget.exits.IO_FAIL
  end
  if abortgrab then
    abort_item()
  end
  return exit_status
end
