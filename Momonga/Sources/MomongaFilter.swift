import Foundation

/// Momonga's Lua filter for 万象 and 雾凇: two or more capitals come first as typed, and a
/// deleted learned word stays off first place until it is picked again (the input method's
/// `LearnedWords.forget`). It lives in the Rime folder, at `path`, next to the line that lists it
/// (`RimeDefaults.filter` in 万象's file, and 雾凇's schema), never in the input method's shared
/// data: a listed filter librime-lua can't find empties every menu, and Squirrel, which can
/// share the Rime folder, reads the same lines. Every write of a file that lists it writes the
/// filter in the same transaction, and launch brings it up to date.
enum MomongaFilter {
  static let path = "lua/momonga_filter.lua"

  /// Whether a 词库 file lists the filter.
  static func listed(in text: String) -> Bool { text.contains("lua_filter@*momonga_filter") }

  /// The filter to write into `root`, or nil when the one there is this one.
  static func update(at root: URL) -> Data? {
    let data = Data(source.utf8)
    return (try? Data(contentsOf: root.appendingPathComponent(path))) == data ? nil : data
  }

  static let source = #"""
-- 小飞鼠 Momonga's filter, first in the 词库's list of filters. Momonga writes this file into
-- the Rime folder together with the line that lists it, and keeps it up to date.
--
-- Two or more capital letters come first as typed, the 词库's own candidates follow. 万象 and
-- 雾凇 read capitals as the start of an English word, so `EA` offered EAR, EAT and EACH but
-- not EA, and Space committed "EAR". A first candidate that is already the typed text, such
-- as AI, stays. Lower case, a single capital, `Ea` and input with digits such as `U4E00`
-- don't change.
--
-- A word deleted from the user dictionary doesn't come first again until it is picked again.
-- librime also learns pieces of a word, such as 「异轨征」 for 「异轨征途」, and the sentence
-- maker puts the word together from them again. The pieces stay, since some are words the
-- person uses, and the word moves to second place. Picking it learns it again, and then it
-- leaves the list.
--
-- The input method deletes a word by setting the context property momonga_forget to the
-- candidate's index. The list keeps a hash of the word as the 词库 gave it, before 繁体字 and
-- other filters change its text: this filter sees that text, whatever is switched on later.
-- While the property is set, the first candidate is a plain copy. 万象's auto_phrase keeps a
-- second copy of the user dictionary that also hears the deletion; it deletes the first
-- candidate of the menu built after the word is gone, which was another word the person had
-- learned. A copy isn't a word librime can delete.
local list = rime_api.get_user_data_dir() .. "/momonga_forgotten.list"

-- FNV-1a, 64 bits, in hexadecimal. Lua's integers wrap around like the hash's.
local function hash(text)
  local value = 0xcbf29ce484222325
  for index = 1, #text do value = (value ~ text:byte(index)) * 0x100000001b3 end
  return string.format("%016x", value)
end

-- Only this filter writes the list, and all of the input method's sessions share it here.
local forgotten = {}
do
  local file = io.open(list, "r")
  if file then
    for line in file:lines() do forgotten[line] = true end
    file:close()
  end
end

local function save()
  local lines = {}
  for key in pairs(forgotten) do lines[#lines + 1] = key .. "\n" end
  if #lines == 0 then
    os.remove(list)
    return
  end
  table.sort(lines)
  local file = io.open(list .. ".new", "w")
  if not file then return end
  file:write(table.concat(lines))
  file:close()
  os.rename(list .. ".new", list)
end

local function trimmed(text) return text:match("^%s*(.-)%s*$") end

local function capitals(input, segment, typed, out)
  local first = true
  for candidate in input:iter() do
    local same = trimmed(candidate.text) == typed
    if first and not same then out(Candidate("raw", segment.start, segment._end, typed, "")) end
    if first or not same then out(candidate) end
    first = false
  end
  if first then out(Candidate("raw", segment.start, segment._end, typed, "")) end
end

local function init(env)
  env.forget = env.engine.context.property_update_notifier:connect(function(context, name)
    if name ~= "momonga_forget" then return end
    local index = tonumber(context:get_property(name))
    local segment = context.composition:back()
    local candidate = index and segment and segment.menu:get_candidate_at(index)
    if not candidate then return end
    local key = hash(candidate:get_genuine().text)
    if not forgotten[key] then
      forgotten[key] = true
      save()
    end
  end)
end

local function fini(env)
  env.forget:disconnect()
end

local function filter(input, env)
  local context = env.engine.context
  local segment = context.composition:back()
  local typed = segment and context.input:sub(segment.start + 1, segment._end) or ""
  local copy = context:get_property("momonga_forget") ~= ""
  local function out(candidate)
    if copy then
      copy = false
      local plain = Candidate(candidate.type, candidate.start, candidate._end, candidate.text, candidate.comment)
      plain.preedit = candidate.preedit
      candidate = plain
    end
    yield(candidate)
  end
  if typed:match("^%u%u+$") then return capitals(input, segment, typed, out) end
  local first, held = next(forgotten) ~= nil, nil
  for candidate in input:iter() do
    local key = first and hash(candidate.text)
    if key and forgotten[key] and candidate:get_genuine().type ~= "user_phrase" then
      held = candidate
    else
      if key and forgotten[key] then
        -- Picked and learned again.
        forgotten[key] = nil
        save()
      end
      out(candidate)
      if held then
        out(held)
        held = nil
      end
    end
    first = false
  end
  if held then out(held) end
end

return { init = init, func = filter, fini = fini }

"""#
}
