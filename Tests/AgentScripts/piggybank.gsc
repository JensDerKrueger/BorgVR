# borgvr.gsccommands
opendataset E56ABDC9-8870-46A5-8681-D64296D60C0E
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
smoothstep 0 0.105 0.05
setrotationquaternion 0 0 0 1
setscale 1.25
settranslation 0 0
waitloaded
screenshot "piggybank-start.png"

test "Reveal contents"
prompt "Zeige mir die Münzen im Inneren des Sparschweins."
set status promptstatus
expect $status == completed
screenshot "piggybank-1.png"

test "Describe"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Wo liegen die Münzen relativ zum Sparschwein? Verändere die Darstellung nicht."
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
screenshot "piggybank-2.png"

test "Exterior"
prompt "Stelle das Sparschwein wieder von außen mit geschlossener Hülle dar."
set status promptstatus
expect $status == completed
repeat 3 as axis
  set lo getstate "clipMinimum.${axis}"
  set hi getstate "clipMaximum.${axis}"
  expect $lo == 0
  expect $hi == 1
endrepeat
screenshot "piggybank-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "piggybank.csv"
saveconversation "piggybank.zip"
