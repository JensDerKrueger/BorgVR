# borgvr.gsccommands
opendataset B370D4EC-2F78-4CA2-ADF9-B46F413AE913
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
screenshot "bonsai-start.png"

test "Upright"
prompt "Richte den Baum so aus, dass sein Topf unten und die Krone oben ist."
set status promptstatus
expect $status == completed
screenshot "bonsai-1.png"

test "Local target"
set before0 getstate transform.scale.0
prompt "Zeige mir vergrößert, wo der Stamm aus dem Topf kommt."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "bonsai-2.png"

test "Fit"
set before0 getstate transform.rotation
prompt "Passe den ganzen Baum samt Topf ins Bild ein, ohne ihn zu drehen."
set status promptstatus
expect $status == completed
set after0 getstate transform.rotation
expect $after0 == $before0
screenshot "bonsai-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "bonsai.csv"
saveconversation "bonsai.zip"
