local function run(load_plugin, ds)
  local store, calls, mode = {}, 0, "ok"
  jarvis = {
    settings = {}, status=function() end, now=function() return 1000 end,
    store={get=function(k) return store[k] end,set=function(k,v) store[k]=v end},
    json={encode=function(x) return x end, decode=function(x) return x end},
    log=function(s) assert(not s:find("secret")) end
  }
  local model=ds and "deepseek-flash" or "qwen-plus"
  local endpoint=ds and "https://api.deepseek.com" or "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"
  local response={content="reply"}
  jarvis.fetch=function(url,opts)
    calls=calls+1
    assert(opts.headers.Authorization=="Bearer secret")
    if mode=="offline" then error("secret") end
    if mode=="invalid" then return {ok=true,body="secret"} end
    if mode~="ok" then return {ok=false,status=mode,body="secret"} end
    if opts.method=="GET" then
      assert(url==endpoint.."/models" and opts.body==nil)
      return {ok=true,body={data={{id=model}}}}
    end
    assert(url==endpoint.."/chat/completions" and opts.body.model==model)
    if ds then assert(opts.body.reasoning_effort=="low") else assert(opts.body.enable_thinking==false) end
    return {ok=true,body={choices={{message=response}},usage={prompt_tokens=100,completion_tokens=10,prompt_cache_hit_tokens=20}}}
  end
  local p=load_plugin()
  local function action(id) return p.panel_action({action=id}).message end
  assert(action("check") and calls==0)
  jarvis.settings={api_key="secret",effort=ds and "low" or "off",pricing="sg qwen-plus 1 2 0.5"}
  assert(action("check"):find(model,1,true))
  for _,v in ipairs({401,403,429,500,"offline","invalid"}) do
    mode=v
    local text=action("check")
    assert(not text:find("secret") and not text:find(model,1,true))
  end
  assert(not store.usage1)
  mode="ok"
  assert(p.chat({messages={}})=="reply")
  local s=store.usage1
  assert(s.calls==1 and s.input==100 and s.cached==20 and s.output==10 and s.unknown==0)
  assert(math.abs(s.high-(ds and 0.00003612 or 0.00011))<1e-10)
  assert(action("usage"):find("100"))
  response={tool_calls={{id="abc",["function"]={name="f",arguments="{}"}}},reasoning_content="private"}
  assert(p.chat({messages={}}).tool_calls[1].name=="f")
  response={content="done"}
  local step={role="assistant",tool_calls={{id="abc"}}}
  assert(p.chat({messages={step}})=="done" and step.reasoning_content=="private")
  if not ds then
    jarvis.settings.region="cn"
    endpoint="https://dashscope.aliyuncs.com/compatible-mode/v1"
    assert(action("check"):find(model,1,true))
    p.chat({messages={}})
    assert(store.usage1.unknown==1)
  end
end
return run