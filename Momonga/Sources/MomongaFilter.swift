import Foundation

/// Momonga's Lua filter for 万象, 雾凇 and the built-in pinyin: letters with capitals come first
/// as typed, a deleted learned word stays off first place until it is picked again (the input
/// method's `LearnedWords.forget`), and the companion's list of learned words reads the user
/// dictionary through it. It lives in the Rime folder, at `path`, next to the line that lists
/// it (`RimeDefaults.filter` in 万象's and the built-in pinyin's files, and 雾凇's schema), never
/// in the input method's shared data: a listed filter librime-lua can't find empties every menu, and Squirrel, which can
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
-- as AI, stays. Letters with any capital among them, such as `iPhone`, `iOS` or `Vision`, also
-- come first when the 词库 would start with a longer word or other capitals (iPhone Duo, iOS版,
-- vision). When it starts with something else, such as 你 for `niA`, nothing changes, and neither
-- do lower case, a single letter and input with digits such as `U4E00`.
--
-- A word deleted from the user dictionary doesn't come first again until it is picked again.
-- librime also learns pieces of a word, such as 「异轨征」 for 「异轨征途」, and the sentence
-- maker puts the word together from them again. The pieces stay, since some are words the
-- person uses, and the word moves to second place. Picking it learns it again, and then it
-- leaves the list.
--
-- 长句增强's language model (lm_rerank_filter, the filter before this one) puts a sentence in
-- front of librime's and names it in the property _lm_rerank_front: "<start> <end> <text>".
-- Then the candidate that would be first without the model is the one checked, and a deleted
-- one goes behind the next as before, with the model's sentence still in front of them. A deleted
-- sentence of the model's own waits behind the next candidate, after a deleted one held there.
-- Without the property (no model, another 词库, or Squirrel reading this folder) nothing changes.
--
-- The companion's list of learned words asks through a session of the input method's own,
-- never one in use. Setting the property momonga_learned to a letter puts the entries of the
-- user dictionary whose code starts with it into momonga_learned_result, one per line: text,
-- text as shown, code, times picked as a whole and weight, separated by tabs. Only words of 2
-- to 8 characters picked as a whole at least once; the companion chooses from them. The
-- built-in pinyin keeps traditional characters and shows them simplified (its option zh_hans).
-- Setting momonga_learned_target to a code and a text, separated by a tab, makes that entry
-- the first candidate of the session's next menu, so the input method can delete it as below.
-- momonga_learned_found says whether there is such an entry.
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

-- Whether `text` is what was typed with more behind it, or with other capitals.
local function completes(text, typed)
  return trimmed(text):sub(1, #typed):lower() == typed:lower()
end

-- `input` from its start, after its first candidate was looked at.
local function restarted(first, step, state, control)
  return { iter = function()
    return function()
      if first then
        local candidate = first
        first = nil
        return candidate
      end
      return step(state, control)
    end
  end }
end

local function length(text)
  local ok, count = pcall(utf8.len, text)
  return ok and count or 0
end

-- The user dictionary's entries for `code`, or whose code starts with `code` when `whole`.
local function entries(env, code, whole)
  env.memory = env.memory or Memory(env.engine, env.engine.schema)
  local found = {}
  if env.memory:user_lookup(code, whole) then
    for entry in env.memory:iter_user() do found[#found + 1] = entry end
  end
  return found
end

local function learned(env, context, letter)
  if letter == "" then return end
  if context:get_option("zh_hans") and not env.simplify then
    env.simplify = Opencc(env.engine.schema.config:get_string("zh_hans/opencc_config") or "t2s.json")
  end
  local simplify = context:get_option("zh_hans") and env.simplify
  local lines = {}
  for _, entry in ipairs(entries(env, letter, true)) do
    local count = length(entry.text)
    if entry.commit_count >= 1 and count >= 2 and count <= 8 and not entry.text:find("[\t\n]") then
      local shown = simplify and simplify:convert(entry.text) or entry.text
      lines[#lines + 1] = string.format("%s\t%s\t%s\t%d\t%.4f\n", entry.text, shown,
        trimmed(entry.custom_code), entry.commit_count, entry.weight)
    end
  end
  context:set_property("momonga_learned_result", table.concat(lines))
end

local function target(env, context, value)
  local code, text = value:match("^([^\t]+)\t([^\t]+)$")
  env.target = nil
  for _, entry in ipairs(code and entries(env, code, false) or {}) do
    if entry.text == text then env.target = entry end
  end
  context:set_property("momonga_learned_found", env.target and "1" or "")
end

local function init(env)
  env.forget = env.engine.context.property_update_notifier:connect(function(context, name)
    if name == "momonga_learned" then return learned(env, context, context:get_property(name)) end
    if name == "momonga_learned_target" then return target(env, context, context:get_property(name)) end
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
  if env.memory then env.memory:disconnect() end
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
  if env.target then
    out(Phrase(env.memory, "user_phrase", segment.start, segment._end, env.target):toCandidate())
    for candidate in input:iter() do out(candidate) end
    return
  end
  if typed:match("^%u%u+$") then return capitals(input, segment, typed, out) end
  if #typed > 1 and typed:match("^%a+$") and typed:match("%u") then
    local step, state, control = input:iter()
    local candidate = step(state, control)
    input = restarted(candidate, step, state, control)
    if candidate and completes(candidate.text, typed) then return capitals(input, segment, typed, out) end
  end
  local first, held = next(forgotten) ~= nil, nil
  -- The language model's sentence, when it put one in front (above).
  local from, to, front
  if first then from, to, front = context:get_property("_lm_rerank_front"):match("^(%d+) (%d+) (.+)$") end
  local later, none = nil, true
  for candidate in input:iter() do
    local model = front ~= nil and candidate.text == front and candidate.start == tonumber(from)
      and candidate._end == tonumber(to)
    if model then front = nil end
    local key = (first or model and none) and hash(candidate.text)
    if key and forgotten[key] and candidate:get_genuine().type ~= "user_phrase" then
      if model then later = candidate else held = candidate end
    else
      if key and forgotten[key] then
        -- Picked and learned again.
        forgotten[key] = nil
        save()
      end
      out(candidate)
      none = false
      if not model then
        if held then
          out(held)
          held = nil
        end
        if later then
          out(later)
          later = nil
        end
      end
    end
    if not model then first = false end
  end
  if held then out(held) end
  if later then out(later) end
end

return { init = init, func = filter, fini = fini }

"""#
}
