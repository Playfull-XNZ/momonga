-- Momonga's own filter, first in the 词库's list of filters. The input method ships it in its
-- shared data, so 词库 updates leave it alone.
--
-- Two or more capital letters come first as typed, the 词库's own candidates follow. 万象 and
-- 雾凇 read capitals as the start of an English word, so `EA` offered EAR, EAT and EACH but
-- not EA, and Space committed "EAR". A first candidate that is already the typed text, such
-- as AI, stays. Lower case, a single capital, `Ea` and input with digits such as `U4E00`
-- don't change.
local function trimmed(text) return text:match("^%s*(.-)%s*$") end

local function capitals(input, segment, typed)
  local first = true
  for candidate in input:iter() do
    local same = trimmed(candidate.text) == typed
    if first and not same then yield(Candidate("raw", segment.start, segment._end, typed, "")) end
    if first or not same then yield(candidate) end
    first = false
  end
  if first then yield(Candidate("raw", segment.start, segment._end, typed, "")) end
end

return function(input, env)
  local context = env.engine.context
  local segment = context.composition:back()
  local typed = segment and context.input:sub(segment.start + 1, segment._end) or ""
  if typed:match("^%u%u+$") then return capitals(input, segment, typed) end
  for candidate in input:iter() do yield(candidate) end
end
