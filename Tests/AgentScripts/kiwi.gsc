# borgvr.gsccommands
opendataset 19AAAB29-6716-4684-A67C-80911A7D747A
setdir AgentTests/$runID
setspeech false
setprompttimeout 300
setfactcache off
clearcontext
set prevParallel getstate renderingOptions.parallelProjection
set prevFov getstate renderingOptions.screenFieldOfViewDegrees
set prevBox getstate renderingOptions.datasetBoundingBoxVisible
set prevBackground getbackground
reset
background gradient 0.05 0.05 0.08 0.05 0.05 0.08
background solid
setparallelprojection false
setfieldofview 45
showboundingbox false
rendermode lighting
smoothstep 0 0.14 0.08
setrotationquaternion 0 0 0 1
setscale 2.4
settranslation 0 0
waitloaded
screenshot "kiwi-start.png"

test "Reveal the interior"
prompt "Zeige mir das Innere der Kiwi, sodass ich die Kerne rund um die Mitte erkenne."
set status promptstatus
expect $status == completed
screenshot "kiwi-1.png"

test "Inspect without changing"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Wie sind die Kerne angeordnet? Lass die Darstellung unverändert."
set status promptstatus
expect $status == completed
set after0 getstate transform
expect $after0 == $before0
set after1 getstate clipMinimum
expect $after1 == $before1
set after2 getstate clipMaximum
expect $after2 == $before2
set after3 getstate renderMode
expect $after3 == $before3
set after4 getstate normalizedIsoValue
expect $after4 == $before4
set after5 gettransferfunction 0
expect $after5 == $before5
screenshot "kiwi-2.png"

test "Reset clipping"
prompt "Setze nur das Clipping vollständig zurück."
set status promptstatus
expect $status == completed
repeat 3 as axis
  set lo getstate "clipMinimum.${axis}"
  set hi getstate "clipMaximum.${axis}"
  expect $lo == 0
  expect $hi == 1
endrepeat
screenshot "kiwi-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "kiwi.csv"
saveconversation "kiwi.zip"
