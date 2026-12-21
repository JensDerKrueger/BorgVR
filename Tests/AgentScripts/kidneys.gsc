# borgvr.gsccommands
opendataset B21CB59D-6E31-4F9B-8459-378C04867BB3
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
smoothstep 0 0.105 0.08
setrotationquaternion 0 0 0 1
setscale 1.25
settranslation 0 0
waitloaded
screenshot "kidneys-start.png"

test "Read the current view"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Wie viele Nieren kannst du in dieser Ansicht erkennen und wo liegen sie relativ zum großen Gefäß in der Mitte? Ändere nichts."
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
screenshot "kidneys-1.png"

test "Image-relative target"
set before0 getstate transform.scale.0
prompt "Zeige mir die Niere auf der linken Bildseite vergrößert."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "kidneys-2.png"

test "Restore bilateral view"
set before0 getstate transform.rotation
prompt "Zeige mir wieder beide Nieren gemeinsam, ohne die Ansicht zu drehen."
set status promptstatus
expect $status == completed
set after0 getstate transform.rotation
expect $after0 == $before0
screenshot "kidneys-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "kidneys.csv"
saveconversation "kidneys.zip"
