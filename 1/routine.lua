-- Made by st.lua from routine.st, edit that instead
local L,plc=...
local X,W,F,T,G,P,io=L.int64,L.wrap,{},{},{},{},{}
io[1]=plc.tag("INCOMINGRPM","REAL")
io[2]=plc.tag("RUNNINGRPM","REAL")
io[3]=plc.tag("TIEBREAKER","BOOL")
io[4]=plc.at("%MX0.0","BOOL",nil)
io[5]=plc.at("%MX0.1","BOOL",nil)
io[6]=plc.at("%MX0.2","BOOL",nil)
F.MAIN={} L.class(F.MAIN)

-- PROGRAM Main
function F.MAIN.init(o)
return o
end
function F.MAIN.new() return F.MAIN.init(setmetatable({},F.MAIN)) end
function F.MAIN.run(o)
do L.line=14
io[5].set((io[2].get()>0))
end
do L.line=15
io[6].set((io[1].get()>0))
end
do L.line=17
if (io[4].get()==true) then
do L.line=18
if ((io[2].get()==0) or (io[5].get()==io[6].get())) then
do L.line=19
io[3].set(false)
end
else
do L.line=21
io[3].set(true)
end
end
end
else
do L.line=24
io[3].set(true)
end
end
end
end

L.extend(F.MAIN,nil,{"MAIN"})
P.MAIN=F.MAIN.new()

local retained={}
return {
source="routine.st",
access={},
tasks={
{interval=nil,single=nil,run=function() do local f=P.MAIN  f:run()  end end},
},
save=function() local d={} for _,r in ipairs(retained) do d[r[1]]=L.snapshot(r[2][r[3]]) end return d end,
restore=function(d) for _,r in ipairs(retained) do L.merge(r[2],{[r[3]]=d[r[1]]}) end end,
}
