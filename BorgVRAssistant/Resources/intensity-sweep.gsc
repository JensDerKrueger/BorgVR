@function sweep_1d_tf
@description "Explore 1D transfer functions to reveal a requested structure when suitable thresholds are unknown. Compare rendered RGBA ramps with available lighting, choose a matching preview and color for the user's request and apply it. Restore the original curve if no preview fits. Stopping leaves the current ramp visible."
@param channel integer "Zero-based transfer-function channel." min=0 max=3 default=0
@modes transfer_function transfer_function_lighting isovalue

# Ask for one historical setting before rendering. A miss or disabled reading returns none.
set detail "Inspect only this volume rendering. Answer all five questions using only visible evidence. Which structures are visible? Which of them are complete and which are only partially visible? Which structures obscure others? What artifacts or distracting remnants are present, and where? How clearly can the three-dimensional shapes be recognized? Ignore background. Do not infer hidden structures. Describe the evidence briefly, at most 35 words total. Do not rank or select."
set target "Require visible evidence for a named target, not intensity alone. Without a specific target prefer coherent detail across the region, not isolated contrast or blank areas."
set quality "Prefer complete, continuous targets with minimal debris, noise and occlusion. Preserve target detail. Prefer lit for 3D shape, unlit for cut-plane detail. For equally good matches or identical descriptions choose the higher threshold, keeping preferred lighting."
set color "Use requested normalized rgb or default white [1,1,1]; null rgb with an ID only for explicit unchanged copies. Return null preview_id and rgb if none fit, no TF change is requested or protected settings would change."
set fallback "Set allow_fallback true only for a missing named target if other settings and viewpoints are allowed."
set policy "$fallback $target $quality $color"
set choice recall "These are historical settings, not the current image. Choose a matching row by its number as preview_id. If the view matters and the descriptions are insufficient, return null to collect fresh evidence. $policy"

if $choice == none
  storetf
  if $can_transfer_function_lighting
    rendermode transfer_function_lighting
  else
    if $can_transfer_function
      rendermode transfer_function
    endif
  endif
  set width 0.06
  set wideWidth 0.20
  set paired $can_transfer_function_lighting * $can_transfer_function
  set cutoff 0.2
  set palette grayscale
  set steps 100
  set total $steps + 1
  # Steps to wait after first reaching the change cutoff (4 = +0.04 at 100 steps).
  # Set to 0 to sample immediately. Falling below the cutoff restarts the wait.
  set candidateDelaySteps 4
  set limit 10
  set size 512
  set count 0
  set crossed -1
  set best -1

  repeat $total as step
    set ready 0
    set threshold $step * 1.0 / $steps
    smoothstep $channel $threshold $width $palette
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
        if $elapsed >= $candidateDelaySteps
          set ready 1
        endif
        if $step == $steps
          set ready 1
        endif
        if $ready
          set crossing $crossed * 1.0 / $steps
          emit row transitions reference_threshold $referenceLow crossed_threshold $crossing changed_fraction $change candidate_id $image candidate_threshold $threshold delay_steps $elapsed
          emit finding candidate_thresholds $threshold
          set referenceLow $threshold
          set reference $image
          set crossed -1
          set count $count + 1
          unset fallback
        endif
      endif
    endif
    if $step == $steps
      if $count == 0
        set reference $fallback
        set referenceLow $fallbackLow
        set ready 1
      endif
    endif
    if $ready
      set opaque $referenceLow + $width
      emit preview $reference channel $channel threshold $referenceLow opaque_from $opaque lighting $can_transfer_function_lighting
      if $paired
        # Keep the midpoint fixed, narrowing the second ramp near intensity zero.
        set center $width / 2 + $referenceLow
        set halfWidth $wideWidth / 2
        if $halfWidth > $center
          set halfWidth $center
        endif
        set low $center - $halfWidth
        set span $halfWidth * 2
        set high $center + $halfWidth
        rendermode transfer_function
        smoothstep $channel $low $span $palette
        set alternate capture $size
        emit preview $alternate channel $channel threshold $low opaque_from $high lighting 0 paired_with $reference
        # Only the original series participates in transition detection.
        rendermode transfer_function_lighting
      endif
    endif
    set completed $step + 1
    progress $completed $total
    if $count >= $limit
      break
    endif
  endrepeat

  restoretf
  emit field mode smoothstep
  if $count == 0
    emit field significant_change false
  else
    emit field significant_change true
  endif

  publish "Each changed_fraction compares a candidate with its reference in the original smooth RGBA series. A paired_with image is an unlit alternative at the same ramp midpoint, not a separate transition."

  if $model
    if $can_select_images
      set choice select_images "$policy"
    else
      describe 1 "$detail"
      set choice select "$policy"
    endif
    # Refine only a selected unlit ramp. Do not apply the intermediate choice.
    set optimize 0
    if $choice == colored
      set optimize 1
    endif
    if $choice == original
      set optimize 1
    endif
    if $optimize
      set lit selected lighting
      if $lit == 0
        set start selected threshold
        set sourceID selected id
        refine
        storetf
        rendermode transfer_function
        repeat 4 as index
          set tenths $index + 2
          set span $tenths / 10.0
          set high $start + $span
          smoothstep $channel $start $span $palette
          set variant capture $size
          emit preview $variant channel $channel threshold $start width $span opaque_from $high lighting 0 refined_from $sourceID
          set completed $index + 1
          progress $completed 4
        endrepeat
        restoretf
        publish "Unlit RGBA variants of $sourceID share a fixed ramp start at $start. Only the width changes. These are not new intensity transitions."
        set contrast "For cut-plane detail, prefer a broad range of distinguishable intensities across the entire requested region. Avoid large uniform white or black areas that hide detail. Ignore background. Prefer a wider ramp if it restores detail without losing the target."
        set refinePolicy "$target $contrast Choose one of these four variants. Return null preview_id to keep the previous choice if no variant fits or an exact copy was requested. The original color is preserved: return null rgb and set allow_fallback false."
        if $can_select_images
          set choice select_images "$refinePolicy"
        else
          describe 1 "$detail"
          set choice select "$refinePolicy"
        endif
      endif
    endif
  endif
endif

if $model
  emit field selection $choice
  if $choice == colored
    apply_colored_preview
  else
    if $choice == original
      apply_preview
    else
      emit note "No sweep preview was selected for the request."
    endif
  endif
endif
