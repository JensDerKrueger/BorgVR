@function sweep_iso
@description "Explore surfaces in ISO mode when a suitable isovalue is unknown. Compare rendered thresholds and apply a preview matching the user's request. Restore the original isovalue if none fits."
@modes isovalue

# Ask for one historical setting before rendering. A miss or disabled reading returns none.
set detail "Inspect only this volume rendering. Answer all five questions using only visible evidence. Which structures are visible? Which of them are complete and which are only partially visible? Which structures obscure others? What artifacts or distracting remnants are present, and where? How clearly can the three-dimensional shapes be recognized? Ignore background. Do not infer hidden structures. Describe the evidence briefly, at most 35 words total. Do not rank or select."
set target "For a specific target select an ISO preview only if the evidence supports recognizing that structure. Otherwise return null for preview_id and rgb. Do not require isolation. Without a specific target choose the most informative coherent view."
set color "Always return null rgb: ISO has no color ramp."
set fallback "Set allow_fallback true only when a specific requested structure was not found and the user allows trying other settings and viewpoints. Otherwise set it false."
set policy "$fallback $target $color"
set choice recall "These are historical settings, not the current image. Choose a matching row by its number as preview_id. If the view matters and the descriptions are insufficient, return null to collect fresh evidence. $policy"

if $choice == none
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
    if $can_select_images
      set choice select_images "$policy"
    else
      describe 1 "$detail"
      set choice select "$policy"
    endif
  endif
endif

if $model
  emit field selection $choice
  if $choice == original
    apply_preview
  else
    emit note "No usable ISO preview was selected. The original isovalue is restored."
  endif
endif
