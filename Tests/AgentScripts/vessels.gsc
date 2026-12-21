# borgvr.gsccommands
opendataset CAD39E04-1F4A-4834-BEA0-A832AD4CDC05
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
isovalueNormalized 0.35
setrotationquaternion -0.70710678 0 0 0.70710678
setscale 1.25
settranslation 0 0
waitloaded
screenshot "vessels-start.png"

test "Isolate a branch"
set before0 getstate transform.scale.0
prompt "Zeige mir eine deutlich erkennbare Gefäßverzweigung vergrößert."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "vessels-1.png"

test "Describe branch"
set before0 getstate transform
set before1 getstate clipMinimum
set before2 getstate clipMaximum
set before3 getstate renderMode
set before4 getstate normalizedIsoValue
set before5 gettransferfunction 0
prompt "Beschreibe kurz den Verlauf der Gefäße an dieser Verzweigung. Bitte nichts verändern."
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
screenshot "vessels-2.png"

test "Return to overview"
set before0 getstate transform.rotation
prompt "Passe das ganze Gefäßnetz wieder ins Bild ein, ohne es zu drehen."
set status promptstatus
expect $status == completed
set after0 getstate transform.rotation
expect $after0 == $before0
screenshot "vessels-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "vessels.csv"
saveconversation "vessels.zip"
