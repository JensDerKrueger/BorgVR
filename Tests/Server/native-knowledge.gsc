# Use an isolated test knowledge directory. Only the local session is changed.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
rendersize 512 512
setfactcache on
rendermode transfer_function_lighting
smoothstep 0 0.53 0.08
setfacts "Test volume: Visible Human head."
prompt "Speichere die aktuelle Ansicht im Datensatzwissen unter dem Namen Knochen."
saveconversation "saved.zip"
exportfacts "knowledge.json"
clearcontext
resettf
setfactcache readonly
prompt "Stelle die gespeicherte Transferfunktion Knochen wieder her."
saveconversation "restored.zip"
clearcontext
prompt "Setze einen kleinen roten Kugelmarker auf die sichtbare Oberfläche in der Bildmitte. Ermittle zuerst den 3D-Punkt aus dem Screenshot."
saveconversation "marker.zip"
screenshot "marker.png" true 512
