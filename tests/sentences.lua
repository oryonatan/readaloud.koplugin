local M = dofile((arg[1] or "readaloud.koplugin") .. "/sentences.lua")
local bad = 0
local function t(text, want)
  local got = {}; for _, r in ipairs(M.split(text)) do got[#got+1] = r.speech; assert(M.split(text)[1].a) end
  local g, w = table.concat(got, " | "), table.concat(want, " | ")
  if g ~= w then bad = bad + 1; print("FAIL\n  got  " .. g .. "\n  want " .. w) end
end
t('He met Mr. Smith. "Hello." Tom left.', {'He met Mr. Smith.', '⟦"Hello."⟧', 'Tom left.'})
t('"Are you the keeper?" she called up. He said that he was. "Good," she said. "Then go."', {'⟦"Are you the keeper?"⟧ she called up.', 'He said that he was.', '⟦"Good,"⟧ she said.', '⟦"Then go."⟧'})
t('“I am.” “So am I.” He laughed… and stopped.', {'⟦“I am.”⟧', '⟦“So am I.”⟧', 'He laughed… and stopped.'})
t('J. R. R. Tolkien wrote it. See p. 12 now. Costs 3.50 today!', {'J. R. R. Tolkien wrote it.', 'See p. 12 now.', 'Costs 3.50 today!'})
t('Was it I? It was I. Really?! Yes.', {'Was it I?', 'It was I.', 'Really?!', 'Yes.'})
t('* * *', {})
t('Chapter 1', {'Chapter 1'})
t('你好。今天很好！再见', {'你好。','今天很好！','再见'})
t("'Come in,' he said. It's Tom's.", {"⟦'Come in,'⟧ he said.", "It's Tom's."})
local long = ("The long road went over the hills and past the river, "):rep(12) .. "and ended."
local r = M.split(long); local prev = 0
for _, p in ipairs(r) do assert(p.a > prev and p.b >= p.a); prev = p.b; if #p.text > 380 then bad = bad + 1 print("long", #p.text) end end
local r2 = M.split(("天地玄黄宇宙洪荒"):rep(60)); for _, p in ipairs(r2) do if #p.text > 380 then bad=bad+1 print("cjk", #p.text) end; if p.text:byte(1) < 0xC0 then bad = bad+1 print("cut char") end end
print("long pieces", #r, "cjk", #r2, bad == 0 and "ALL PASS" or bad .. " FAILED")
