# borgvr.gsccommands
# Run in separate output directories on the Mac and server. See Renderer/README.md.
# p = perspective, o = orthographic.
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
waitloaded
screenshot "p45.png" true
setparallelprojection true
waitloaded
screenshot "o45.png" true

# Off-center, wider field of view.
settranslation 0.19 -0.09
setscale 2.1
setfieldofview 63
setparallelprojection false
waitloaded
screenshot "p63.png" true
setparallelprojection true
waitloaded
screenshot "o63.png" true
settranslation 0 0
setscale 0.5
setfieldofview 110
setparallelprojection false
waitloaded
screenshot "p110.png" true
setparallelprojection true
waitloaded
screenshot "o110.png" true

# Orthographic rays now use LOD 1, perspective rays can change levels.
setscale 0.41
setparallelprojection false
waitloaded
screenshot "pLod1.png" true
setparallelprojection true
waitloaded
screenshot "oLod1.png" true

setfieldofview 45
setscale 1.48
rendermode tf
smoothstep 0 0.30 0.09
setopacityadaptivesampling false
setparallelprojection false
waitloaded
screenshot "pTF.png" true
setparallelprojection true
waitloaded
screenshot "oTF.png" true

# Portrait framing uses the vertical, not the shorter, dimension.
resize 1024 1280 pixels content
setscale 1.2
setfieldofview 50
rendermode iso
settranslation -0.07 0.06
setparallelprojection false
waitloaded
screenshot "pPortrait.png" true
setparallelprojection true
waitloaded
screenshot "oPortrait.png" true
