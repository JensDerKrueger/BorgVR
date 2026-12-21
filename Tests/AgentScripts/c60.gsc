# borgvr.gsccommands
opendataset 90C26C6A-5A02-40EA-AA59-37E3E7022BF9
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
rendermode iso
isovalueNormalized 0.44
setrotationquaternion 0 0 0 1
setscale 1.3
settranslation 0 0
waitloaded
screenshot "c60-start.png"

test "Negative control"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Siehst du in dieser Darstellung eine Schraube? Bitte nur antworten, nichts ändern."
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
screenshot "c60-1.png"

test "Explicit ISO"
prompt "Stelle den normierten Isowert auf 0,70."
set status promptstatus
expect $status == completed
set value getstate normalizedIsoValue
expect $value > 0.699
expect $value < 0.701
set mode getstate renderMode
expect $mode == isovalue
screenshot "c60-2.png"

test "Repetition"
prompt "Stelle den normierten Isowert auf 0,70."
set status promptstatus
expect $status == completed
set value getstate normalizedIsoValue
expect $value > 0.699
expect $value < 0.701
set mode getstate renderMode
expect $mode == isovalue
screenshot "c60-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "c60.csv"
saveconversation "c60.zip"
