local endpoints = {
  global="https://api.deepseek.com",
}
local fallback = "deepseek-flash"
local default_region = "global"
local function config()
  local cfg = jarvis.settings
  local region = cfg.region or default_region
  local endpoint = assert(endpoints[region], "Выберите регион")
  local key = (cfg.api_key or ""):match("^%s*(.-)%s*$")
  return cfg, region, endpoint, key
end

local function problem(status)
  if status == 401 then return "Сервер отклонил ключ. Проверьте сохранённый ключ и регион." end
  if status == 403 then return "Сервер запретил доступ. Проверьте права ключа и регион." end
  if status == 429 then return "Превышен лимит запросов. Повторите позже." end
  if not status or status == 0 then return "Нет ответа сервера. Проверьте сеть и регион." end
  return "Сервер вернул HTTP " .. tostring(status)
end

local function check()
  local cfg, _, url, key = config()
  if key == "" then return "Сначала сохраните API-ключ." end
  local start = jarvis.now()
  local ok, r = pcall(jarvis.fetch, url .. "/models", {
    method="GET", timeout_ms=10000, headers={Authorization="Bearer " .. key}
  })
  if not ok then return problem(0) end
  if not r.ok then return problem(r.status) end
  local parsed, result = pcall(jarvis.json.decode, r.body)
  if not parsed or type(result) ~= "table" or type(result.data) ~= "table" then
    return "Ответ получен, но сервер не вернул список моделей. Ключ не подтверждён."
  end
  local model = cfg.model or fallback
  local found = false
  for _, item in ipairs(result.data) do
    if type(item) == "table" and item.id == model then found = true end
  end
  return ("Сервер принял ключ за %d мс. %s %s"):format(jarvis.now()-start, model,
    found and "есть в списке моделей." or "отсутствует в списке. Проверьте выбор модели.")
end

local function tariff(_,model)
  if model=="deepseek-flash" then return 0.30,1.20,0.006,0.5 end
  if model=="deepseek-v4-pro" then return 1.32,3.96,0.044,0.5 end
end
local function stats()
  return jarvis.store.get("usage1") or {calls=0, input=0, output=0, cached=0, low=0, high=0, unknown=0}
end

local function account(region,model,u)
  local s = stats()
  s.calls = s.calls+1
  if type(u)=="table" and type(u.prompt_tokens)=="number" and type(u.completion_tokens)=="number" then
    local input, output = u.prompt_tokens, u.completion_tokens
    local details = type(u.prompt_tokens_details)=="table" and u.prompt_tokens_details or {}
    local hit = u.prompt_cache_hit_tokens or details.cached_tokens
    if type(hit) ~= "number" then hit = 0 end
    hit = math.max(0,math.min(input,hit))
    s.input,s.output,s.cached = s.input+input,s.output+output,s.cached+hit
    local rate,out,cache,discount = tariff(region,model)
    if rate then
      local usd = ((input-hit)*rate + hit*cache + output*out)/1000000
      s.low,s.high = s.low+usd*discount,s.high+usd
    else s.unknown=s.unknown+1 end
    jarvis.log(("tokens input=%d cached=%d output=%d"):format(input,hit,output))
  else s.unknown=s.unknown+1 end
  jarvis.store.set("usage1",s)
end

local function panel(req)
  if req.action=="check" then return {message=check()} end
  if req.action=="usage" then
    local s=stats()
    local cost = s.calls==s.unknown and "нет оценки" or
      (s.low==s.high and ("$%.6f"):format(s.high) or ("$%.6f–$%.6f"):format(s.low,s.high))
    return {message=("Всего запросов %d. Вход %d, из кэша %d, выход %d. Оценка LLM %s. Без оценки %d."):format(
      s.calls,s.input,s.cached,s.output,cost,s.unknown)}
  end
  return {message="Неизвестная команда"}
end

-- Stock 0.11.9 omits reasoning_content on tool round trips. Keep only
-- pending call contexts in RAM and discard after use or 90 seconds.
local pending = {}
local function restore(messages)
  local now=jarvis.now()
  for id,v in pairs(pending) do if now-v.at>90000 then pending[id]=nil end end
  for _,m in ipairs(messages) do
    if m.role=="assistant" and type(m.tool_calls)=="table" and m.tool_calls[1] then
      local id=m.tool_calls[1].id
      if pending[id] then m.reasoning_content=pending[id].text end
    end
  end
end

local function chat(req)
  local cfg,region,url,key=config()
  if key=="" then error("Укажите API-ключ") end
  local model=req.model
  if not model or model=="" then model=cfg.model or fallback end
  local body={messages=req.messages,model=model}
  restore(body.messages)
  if req.tools and #req.tools>0 then body.tools=req.tools end
  local effort=cfg.effort or "low"
  body.thinking={type=effort=="off" and "disabled" or "enabled"}
  if effort~="off" then body.reasoning_effort=effort end
  local ok,r=pcall(jarvis.fetch,url.."/chat/completions",{
    method="POST",timeout_ms=18000,body=jarvis.json.encode(body),
    headers={Authorization="Bearer "..key,["Content-Type"]="application/json"}
  })
  if not ok then error(problem(0)) end
  if not r.ok then error(problem(r.status)) end
  local valid,data=pcall(jarvis.json.decode,r.body)
  if not valid or type(data)~="table" then error("Некорректный ответ сервера") end
  if not pcall(account,region,model,data.usage) then jarvis.log("Не удалось обновить статистику") end
  local msg=data.choices and data.choices[1] and data.choices[1].message
  if type(msg)~="table" then error("Нет ответа модели") end
  local text=type(msg.content)=="string" and msg.content or ""
  if type(msg.tool_calls)=="table" and #msg.tool_calls>0 then
    local out={text=text,tool_calls={}}
    if type(msg.reasoning_content)=="string" then
      local id=msg.tool_calls[1].id
      if id then pending[id]={at=jarvis.now(),text=msg.reasoning_content} end
    end
    for i,c in ipairs(msg.tool_calls) do
      local fn=c["function"]
      out.tool_calls[i]={id=c.id,name=fn.name,arguments=fn.arguments}
    end
    return out
  end
  for _,m in ipairs(body.messages) do
    if type(m.tool_calls)=="table" and m.tool_calls[1] and m.tool_calls[1].id then pending[m.tool_calls[1].id]=nil end
  end
  if text=="" then error("Пустой ответ модели") end
  return text
end

local function status(cfg)
  jarvis.status((cfg.api_key or "")~="" and "Ключ сохранён" or "Укажите API-ключ")
end
return {init=function() status(jarvis.settings) end,configure=function(cfg) pending={} status(cfg) end,
  chat=chat,panel_action=panel}
