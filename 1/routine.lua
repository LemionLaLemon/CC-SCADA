-- Made by st.lua from routine.st, edit that instead
local L,plc=...
local X,W,F,T,G,P,io=L.int64,L.wrap,{},{},{},{},{}
io[1]=plc.tag("INCOMINGRPM","REAL")
io[2]=plc.tag("RUNNINGRPM","REAL")
io[3]=plc.tag("TIEBREAKER","BOOL")
io[4]=plc.tag("REVERSEPOWERANN","BOOL")
io[5]=plc.tag("INCOMINGTRIPPEDANN","BOOL")
io[6]=plc.tag("INCOMINGGEARSHIFT","BOOL")
io[7]=plc.at("%MX0.0","BOOL",nil)
io[8]=plc.at("%MX0.1","BOOL",nil)
io[9]=plc.at("%MX0.2","BOOL",nil)
io[10]=plc.at("%MX0.3","BOOL",nil)
io[11]=plc.at("%MX0.4","BOOL",nil)
io[12]=plc.at("%MX0.5","BOOL",nil)
F.MAIN={} L.class(F.MAIN)

-- PROGRAM Main
function F.MAIN.init(o)
o.SHIFTDELAY=L.fb.TON.new()
return o
end
function F.MAIN.new() return F.MAIN.init(setmetatable({},F.MAIN)) end
function F.MAIN.run(o)
do L.line=20
io[8].set((io[2].get()>0))
end
do L.line=21
io[9].set(((io[1].get()>0)~=io[11].get()))
end
do L.line=22
io[12].set(((((io[8].get()==io[9].get()) and (io[1].get()==64)) and (io[2].get()<=io[1].get())) and io[3].get()))
end
do L.line=24
if (io[2].get()==0) then
do L.line=25
io[10].set(false)
end
else
do L.line=27
io[10].set((io[8].get()~=io[9].get()))
end
end
end
do L.line=30
if ((W.REAL(math.abs(io[1].get()))>64) or (W.REAL(math.abs(io[2].get()))>64)) then
do L.line=31
io[7].set(false)
end
end
end
do L.line=34
do local f=o.SHIFTDELAY f.IN=((io[7].get() and (io[1].get()~=0)) and (io[11].get()==io[10].get())) f.PT=500 L.fb.TON.run(f)  end
end
do L.line=37
io[5].set((io[1].get()==0))
end
do L.line=38
io[4].set(((io[10].get()~=io[11].get()) and (not io[5].get())))
end
do L.line=40
io[3].set((not o.SHIFTDELAY.Q))
end
do L.line=42
if io[3].get() then
do L.line=43
io[11].set(io[10].get())
end
end
end
do L.line=46
io[6].set(io[11].get())
end
end

L.extend(F.MAIN,nil,{"MAIN"})
P.MAIN=F.MAIN.new()

local retained={}
return {
source="routine.st",
access={},
symbols={{name="SyncCommand",owner="Main",addr="%MX0.0",type="BOOL"},
{name="RunningIsPositive",owner="Main",addr="%MX0.1",type="BOOL"},
{name="IncomingIsPositive",owner="Main",addr="%MX0.2",type="BOOL"},
{name="ReverseRequired",owner="Main",addr="%MX0.3",type="BOOL"},
{name="Reverse",owner="Main",addr="%MX0.4",type="BOOL"},
{name="SyncPermissive",owner="Main",addr="%MX0.5",type="BOOL"},},
tasks={
{interval=nil,single=nil,run=function() do local f=P.MAIN  f:run()  end end},
},
save=function() local d={} for _,r in ipairs(retained) do d[r[1]]=L.snapshot(r[2][r[3]]) end return d end,
restore=function(d) for _,r in ipairs(retained) do L.merge(r[2],{[r[3]]=d[r[1]]}) end end,
}
