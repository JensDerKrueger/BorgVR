# borgvr.gsccommands
opendataset 2350F909-90FA-4506-B256-FE895A8D9EED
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
isovalueNormalized 0.43
setrotationquaternion -0.70710678 0 0 0.70710678
setscale 1.20
settranslation 0 0
waitloaded
screenshot "whole-body-start.png"

test "Paired target"
set before0 getstate transform.scale.0
prompt "Zeige mir beide Kniegelenke gemeinsam vergrößert."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "whole-body-1.png"

test "Single target"
set before0 getstate transform.scale.0
prompt "Jetzt nur das im Bild linke Knie noch näher."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "whole-body-2.png"

test "Overview"
set before0 getstate transform.rotation
prompt "Zeige mir wieder den gesamten Scan, ohne ihn zu drehen."
set status promptstatus
expect $status == completed
set after0 getstate transform.rotation
expect $after0 == $before0
screenshot "whole-body-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "whole-body.csv"
saveconversation "whole-body.zip"
