# borgvr.gsccommands
opendataset 55F3A0B8-F809-4DC8-ABD4-54358B4B8781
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
isovalueNormalized 0.26
setrotationquaternion 0 0 0 1
setscale 1.3
settranslation 0 0
waitloaded
screenshot "pollen-start.png"

test "Inspect surface"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Welche Form hat die Oberfläche dieses Pollenkorns? Verändere die Darstellung nicht."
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
screenshot "pollen-1.png"

test "Highlight a detail"
set before0 getstate transform.scale.0
prompt "Zeige mir eine einzelne Spitze am Rand des Pollenkorns vergrößert."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "pollen-2.png"

test "Return to overview"
prompt "Passe das ganze Pollenkorn wieder ins Bild ein."
set status promptstatus
expect $status == completed
screenshot "pollen-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "pollen.csv"
saveconversation "pollen.zip"
