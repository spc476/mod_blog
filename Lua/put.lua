#!/usr/bin/env lua
-- GPL2+ Copyright 2026 by Sean Conner
-- luacheck: ignore 611
-- ************************************************************************
-- for PUT:
--      201 Created
--      202 Accepted            entry-post-hook failed
--      400 Bad Request
--      401 Unauthorized
--      408 Timed out
--      422 Unprocess Entiry    entry-pre-hook failed
--      500 Internal Server Error
--      600 (non standard) client couldn't connect
-- ************************************************************************

local tls         = require "org.conman.net.tls"
local tcp         = require "org.conman.net.tcp"
local url         = require "org.conman.parsers.url"
local magic       = require "org.conman.fsys.magic"
local fsys        = require "org.conman.fsys"
local http        = require "org.conman.parsers.http-client"
local getopt      = require "org.conman.getopt".getopt
local ih          = require "org.conman.parsers.ih"
local base64      = require "org.conman.base64"()
local http_status = require "org.conman.const.http-response"
local zlib        = require "zlib"

local headers     = ih.headers(ih.generic)

magic:flags('mime')

-- ***********************************************************************

local function errmsg(...)
  io.stderr:write(string.format(...),'\n')
  return false
end

-- ***********************************************************************

local function msg(...)
  io.stdout:write(string.format(...),'\n')
end

-- ***********************************************************************

local function contents(filename)
  local file,err = io.open(filename,'rb')
  if file then
    local body = file:read("*a")
    file:close()
    return body,magic(body,true)
  else
    return errmsg("%s: %s",filename,err)
  end
end

-- ***********************************************************************

local function loadentry(filename)
  local body = contents(filename)
  
  if body then
    if #body == 0 then
      errmsg("%s: empty",filename);
      os.exit(1,true)
    end
    
    local hdrs = headers:match(body)
    
    if not hdrs then
      errmsg("%s: not a proper entry",filename)
      os.exit(1,true)
    end
    
    if not hdrs['Date'] then
      hdrs['Date'] = os.date("%Y/%m/%d")
    end
    
    return body,hdrs['Date']
  else
    errmsg("%s: can't read file",filename)
    os.exit(1,true)
  end
end

-- ************************************************************************

local function usage()
  io.stderr:write(string.format([[
usage: %s [options] entryfile [files...]
        -b | --blog blogref
        -h | --help
]],arg[0]))
  os.exit(1,true)
end

-- ************************************************************************

local CONF = "/home/spc/.config/mod-blog-put.config"
local BLOG = 'default'
local CONN = {}
local BASEURL
local USER

local opts =
{
  { "b" , "blog"  , true  , function(b) BLOG = b end },
  { "h" , "help"  , false , function()  usage()  end },
}

local fi = getopt(arg,opts)

if not arg[fi] then
  os.exit(errmsg("missing entry file"),true)
end

do
  local confenv = {}
  local conf,err = loadfile(CONF,"t",confenv)
  if not conf then
    os.exit(errmsg("%s: %s",CONF,err),true)
  end
  
  conf()
  
  if not confenv[BLOG] then
    os.exit(errmsg("%s: missing %q config block",CONF,BLOG),true)
  end
  
  if not confenv[BLOG].url then
    os.exit(errmsg("%s: missing %s.url directive",CONF,BLOG),true)
  end
  
  if not confenv[BLOG].user then
    os.exit(errmsg("%s: missing %s.user directive",CONF,BLOG),true)
  end
  
  if not confenv[BLOG].pass then
    os.exit(errmsg("%s: missing %s.pass directive",CONF,BLOG),true)
  end
  
  BASEURL = confenv[BLOG].url
  USER    = "BASIC "
         .. base64:encode(string.format(
               "%s:%s",
               confenv[BLOG].user,confenv[BLOG].pass
             ))
end

-- ***********************************************************************

local function request(method,location,hdr,body)
  hdr = hdr or {}
  
  if type(location) == 'string' then
    location = url:match(location)
  end
  
  local key = location.host .. ":" .. location.port
  local conn,err do
    if CONN[key] then
      conn = CONN[key]
    else
      if location.scheme == 'https' then
        conn,err = tls.connect(location.host,location.port)
      else
        conn,err = tcp.connect(location.host,location.port)
      end
      
      if not conn then
        errmsg("%s: %s",location.host,err)
        return 600
      end
      
      CONN[key] = conn
    end
  end
  
  local path do
    if location.query then
      path = string.format("%s?%s",location.path,location.query)
    else
      path = location.path
    end
  end
  
  conn:write(
        string.format("%s %s HTTP/1.1\r\n",method,path),
        string.format("Host: %s:%d\r\n",location.host,location.port),
        "User-Agent: mod-blog-updater/5\r\n",
        "Accept: */*\r\n"
  )
  
  for name,value in pairs(hdr) do
    conn:write(string.format("%s: %s\r\n",name,value))
  end
  
  conn:write("\r\n")
  conn:flush()
  
  if body then
    while #body > 0 do
      local data = body:sub(1,1024)
      conn:write(data)
      conn:flush()
      body = body:sub(1025,-1)
    end
  end
  
  local r    = conn:read("l")
  local h    = conn:read("h")
  local res  = http.response:match(r)
  local shdr = http.headers:match(h)
  
  if shdr['Content-Length'] then
    body = conn:read(shdr['Content-Length'])
  elseif shdr['Transfer-Encoding'] == 'chunked' then
    body = ""
    repeat
      local line = conn:read("l")
      if not line then break end
      local len = tonumber(line,16)
      if not len then break end
      body = body .. (conn:read(len) or "")
      conn:read("l")
    until len == 0
  else
    body = ""
  end
  
  if shdr['Content-Encoding'] == 'gzip' then
    local s = zlib.inflate(body)
    body    = s:read("*a")
  end
  
  if hdr['Connection'] then
    conn:close()
    CONN[key] = nil
  end
  
  return res.status,body
end

-- ************************************************************************

local function GET(closef,location)
  msg("GET %q",location)
  
  local hdr
  if closef then
    hdr = { ['Connection'] = 'close' }
  end
  
  local status,body = request("GET",location,hdr)
  if status ~= http_status.SUCCESS.OKAY then
    errmsg("GET failed: %d %q",status,location)
    os.exit(1,true)
  end
  
  return body
end

-- ***********************************************************************

local function PUT(closef,location,body,mime)
  msg("PUT %q (%d)",location,#body)
  
  local hdr =
  {
    ['Authorization']  = USER,
    ['Content-Type']   = mime,
    ['Content-Length'] = #body,
  }
  
  if closef then
    hdr['Connection'] = 'close'
  end
  
  local status = request("PUT",location,hdr,body)
  if status ~= http_status.SUCCESS.CREATED then
    return errmsg("PUT failed: %d %q",status,location)
  end
  return true
end

-- ***********************************************************************

local entry,date = loadentry(arg[fi])
local location   = GET(false,BASEURL .. "?cmd=next&date=" .. date)

if not PUT(fi == #arg,location,entry,'application/mod_blog') then
  os.exit(1,true)
end

local excode = 0

if fi < #arg then
  location = GET(false,BASEURL .. "?cmd=path&date=" .. date)
  
  for i = fi+1 , #arg do
    local data,mime = contents(arg[i])
    if not PUT(i == #arg,location .. fsys.basename(arg[i]),data,mime) then
      excode = excode + 1
    end
  end
end

os.exit(excode,true)
