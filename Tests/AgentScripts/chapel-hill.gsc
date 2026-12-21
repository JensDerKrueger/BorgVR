# borgvr.gsccommands
opendataset BC1F5CB7-B960-4E80-BF5D-29EB876B3E7E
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
isovalueNormalized 0.22
setrotationquaternion 0 0 0 1
setscale 1.25
settranslation 0 0
waitloaded
screenshot "chapel-hill-start.png"

test "Reveal bone"
prompt "Zeig mir die Knochen."
set status promptstatus
expect $status == completed
screenshot "chapel-hill-1.png"

test "Frontal view"
prompt "Dreh den Schädel so, dass ich von vorne in beide Augenhöhlen schaue."
set status promptstatus
expect $status == completed
screenshot "chapel-hill-2.png"

test "Local target"
set before0 getstate transform.scale.0
prompt "Vergrößere die Augenhöhle auf der rechten Bildseite."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "chapel-hill-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "chapel-hill.csv"
saveconversation "chapel-hill.zip"
