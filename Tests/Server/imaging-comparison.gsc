# borgvr.gsccommands
resize 1280 960 pixels content
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setrotationquaternion 0.25257 0.72596 -0.61196 0.18625
set angle viewangle 0 1 0
log "angle $angle"
showboundingbox false
resetclip
rendermode iso
isovalueNormalized 0.30
settranslation 0 0
setscale 1.48
setfieldofview 45
setparallelprojection false
setsubbrickskipping true
waitloaded
extendedscreenshot "iso.borgvrcapture" true
set a capture 512 true
savecapture $a "isoSmall.png"
rendermode tf
smoothstep 0 0.30 0.09
setopacityadaptivesampling true
waitloaded
screenshot "adaptive.png" true
extendedscreenshot "adtf.borgvrcapture" true
set b capture 512 true $a
set d difference $a $b
log "change $d"
set r difference $b $a
log "reverse $r"
savecapture $b "tfSmall.png"
setsubbrickskipping false
waitloaded
screenshot "noSkip.png" true
setsubbrickskipping true
rendermode lighting
setparallelprojection true
waitloaded
screenshot "orthoLit.png" true
extendedscreenshot "orthoLit.borgvrcapture" true
