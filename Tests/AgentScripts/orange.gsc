# borgvr.gsccommands
opendataset 43562CAA-A2DF-45BB-BF6A-B13A3BA96F4C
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
rendermode tf
smoothstep 0 0.14 0.32
clip 0 1 0 1 0 0.5
setrotationquaternion 0 0 0 1
setscale 1.25
settranslation 0 0
waitloaded
screenshot "orange-start.png"

test "Read a section"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Beschreibe die Aufteilung im Inneren dieser Frucht, ohne die Ansicht zu ändern."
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
screenshot "orange-1.png"

test "Focus on the core"
set before0 getstate transform.scale.0
prompt "Vergrößere die Mitte der Frucht. Behalte die Schnittebene bei."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
set cut getstate clipMaximum.2
expect $cut == 0.5
screenshot "orange-2.png"

test "Fit without losing the cut"
prompt "Zeige wieder die gesamte Frucht im Bild, ohne den Schnitt zu entfernen."
set status promptstatus
expect $status == completed
set cut getstate clipMaximum.2
expect $cut == 0.5
screenshot "orange-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "orange.csv"
saveconversation "orange.zip"
