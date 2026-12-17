# Inspect surfaces without changing the active ISO rendering mode.
storeiso
set cutoff 0.2
set steps 100
set total $steps + 1
set delay 4
set limit 10
set size 512
set count 0
set crossed -1
set best -1

repeat $total as step
  set threshold $step * 1.0 / $steps
  isovalue $threshold
  if $step == 0
    set reference capture $size
    set referenceLow $threshold
    set fallback $reference
    set fallbackLow $threshold
  else
    set image capture $size $reference
    set change difference $reference $image
    if $change < $cutoff
      set crossed -1
      if $count == 0
        if $change > $best
          set best $change
          set fallback $image
          set fallbackLow $threshold
        endif
      endif
    else
      if $crossed < 0
        set crossed $step
      endif
      set elapsed $step - $crossed
      set ready 0
      if $elapsed >= $delay
        set ready 1
      endif
      if $step == $steps
        set ready 1
      endif
      if $ready
        set crossing $crossed * 1.0 / $steps
        emit preview $image isovalue $threshold
        emit row transitions reference_threshold $referenceLow crossed_threshold $crossing changed_fraction $change candidate_id $image candidate_threshold $threshold delay_steps $elapsed
        emit finding candidate_isovalues $threshold
        set referenceLow $threshold
        set reference $image
        set count $count + 1
        set crossed -1
        unset fallback
      endif
    endif
  endif
  set completed $step + 1
  progress $completed $total
  if $count >= $limit
    break
  endif
endrepeat

if $count == 0
  emit preview $fallback isovalue $fallbackLow
  emit field significant_change false
else
  emit field significant_change true
endif
restoreiso
emit field mode isovalue
publish "Only the normalized isovalue varied. The initial isovalue was restored before selection. Image change does not identify a material."

if $model
  set series "These are views of the same volume at the same pose and scale, in order of increasing isovalue. Compare the same regions across images. Higher thresholds exclude lower values and may fragment surfaces."
  set detail "Describe visible structures and their location, occlusion and surface continuity in one or two short sentences per image. Identify empty images or sparse fragments. Do not rank, select or infer identity from intensity alone."
  describe 5 "$series $detail"
  set target "For a specific target select an ISO preview only if the description supports recognizing that structure. Otherwise return null for preview_id and rgb. Do not require isolation. Without a specific target choose the most informative coherent view."
  set fallback "Set allow_fallback true only when a specific requested structure was not found and the user allows trying other settings and viewpoints. Otherwise set it false."
  set choice select "$fallback $target Return null preview_id only if no view is usable for the request. Always return null rgb: ISO has no color ramp."
  emit field selection $choice
  if $choice == original
    apply_preview
  else
    emit note "No usable ISO preview was selected. The original isovalue is restored."
  endif
endif
