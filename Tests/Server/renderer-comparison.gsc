# borgvr.gsccommands
resize 1280 960 pixels content
opendataset 90C26C6A-5A02-40EA-AA59-37E3E7022BF9
waitloaded
showboundingbox false
hideobjects false
setrotationquaternion 0 0 0 1
settranslation 0 0
setscale 1.4
setfieldofview 45
setparallelprojection false
rendermode iso
isovalueNormalized 0.4
clearobjects
resetclip
resetlighting
screenshot compare-iso.png true
screenshot compare-downsample.png true 437
screenshot compare-maxwidth.png true 2000
setmeshinstance 10000000-0000-4000-8000-000000000001 00000000-0000-4000-8000-000000000001 Quad 1e-10 0 5e-10 0 0 0 1 1 1 1 true
screenshot compare-mesh.png true
clearobjects
rendermode tf
smoothstep 0 0.3 0.09
screenshot compare-tf.png true
rendermode lighting
screenshot compare-lit.png true
showboundingbox true
setrotationquaternion 0 .258819045 0 .965925826
screenshot compare-box.png true
setparallelprojection true
screenshot compare-box-ortho.png true
showboundingbox false
setrotationquaternion 0 0 0 1
setparallelprojection true
screenshot compare-ortho.png true
setparallelprojection false
loadtf comparison.tf2d
rendermode tf2d
screenshot compare-2d.png true
rendermode lighting2d
screenshot compare-2dlit.png true
rendermode iso
clip 0 1 0 1 0 .58
screenshot compare-clip.png true
resetclip
neweditstate cut
erasevolume 3.55e-10 3.55e-10 5.3e-10 2.45e-10
waitvolumeedits
screenshot compare-edit.png true
selecteditstate original
screenshot compare-original.png true
opendataset 0A000000-0000-4000-8000-000000000001
waitloaded
showboundingbox false
resetclip
setrotationquaternion 0 0 0 1
settranslation 0 0
setscale 1.4
setfieldofview 45
setparallelprojection false
resetlighting
rendermode tf
smoothstep 0 .28 .12
smoothstep 1 .55 .08
screenshot compare-dual.png true
clearobjects
clearmeasurements
hideobjects false
hidemeasurements false
addspheremarker ball .32 .52 .85 .038 .9 .3 .1
adddirectionalmarker arrow .56 .65 .84 .035 .2 .8 .4 1 0 0
addstrokemarker stroke .009 .3 .4 1 .2 .3 .8 .4 .4 .9 .55 .31 .84 .8 .47 .87
screenshot compare-markers.png true
clearobjects
setmeasurement 10000000-0000-4000-8000-000000000001 length length 10000000-0000-4000-8000-000000000002 .18 .24 .88 10000000-0000-4000-8000-000000000003 .45 .28 .93 10000000-0000-4000-8000-000000000004 .66 .22 .86
setmeasurement 10000000-0000-4000-8000-000000000005 area area 10000000-0000-4000-8000-000000000006 .19 .45 .86 10000000-0000-4000-8000-000000000007 .42 .44 .86 10000000-0000-4000-8000-000000000008 .32 .69 .86
setmeasurement 10000000-0000-4000-8000-000000000009 volume volume 10000000-0000-4000-8000-000000000010 .50 .38 .88 10000000-0000-4000-8000-000000000011 .77 .36 .86 10000000-0000-4000-8000-000000000012 .62 .64 .9 10000000-0000-4000-8000-000000000013 .58 .50 .65
savemeasurements compare.measurement
clearmeasurements
loadmeasurements compare.measurement
screenshot compare-measured.png true
clearmeasurements
opendataset 0A000000-0000-4000-8000-000000000002
waitloaded
showboundingbox false
resetclip
setrotationquaternion 0 0 0 1
settranslation 0 0
setscale 1.4
setfieldofview 45
setparallelprojection false
resetlighting
screenshot compare-rgba.png true
opendataset 0A000000-0000-4000-8000-000000000003
waitloaded
showboundingbox false
resetclip
setrotationquaternion 0 0 0 1
settranslation 0 0
setscale 1.4
setfieldofview 45
setparallelprojection false
resetlighting
screenshot compare-astc4.png true
opendataset 0A000000-0000-4000-8000-000000000004
waitloaded
showboundingbox false
resetclip
setrotationquaternion 0 0 0 1
settranslation 0 0
setscale 1.4
setfieldofview 45
setparallelprojection false
resetlighting
screenshot compare-astc8.png true
