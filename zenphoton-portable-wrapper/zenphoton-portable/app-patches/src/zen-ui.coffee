#
#   Zen Photon Garden.
#
#   Copyright (c) 2013 Micah Elizabeth Scott <micah@scanlime.org>
#
#   Permission is hereby granted, free of charge, to any person
#   obtaining a copy of this software and associated documentation
#   files (the "Software"), to deal in the Software without
#   restriction, including without limitation the rights to use,
#   copy, modify, merge, publish, distribute, sublicense, and/or sell
#   copies of the Software, and to permit persons to whom the
#   Software is furnished to do so, subject to the following
#   conditions:
#
#   The above copyright notice and this permission notice shall be
#   included in all copies or substantial portions of the Software.
#
#   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
#   EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
#   OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
#   NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
#   HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
#   WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
#   FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
#   OTHER DEALINGS IN THE SOFTWARE.
#


class UndoTracker
    constructor: (@renderer) ->
        @undoQueue = []
        @redoQueue = []

    checkpoint: ->
        # A new edit invalidates any redo history: clear the redo queue before
        # recording this checkpoint, so Redo cannot restore an obsolete state
        # after the user undoes and then makes a different edit.
        @redoQueue.length = 0
        @undoQueue.push(@checkpointData())

    checkpointData: ->
        return @renderer.getState()

    restore: (record) ->
        @renderer.setState(record)

    undo: ->
        if @undoQueue.length
            @redoQueue.push(@checkpointData())
            @restore(@undoQueue.pop())

    redo: ->
        if @redoQueue.length
            # Push current state onto the undo stack directly (not via
            # checkpoint(), which would wipe the redo queue we're about to
            # pop from), then restore the redo entry.
            @undoQueue.push(@checkpointData())
            @restore(@redoQueue.pop())


class GardenUI
    constructor: (canvasId) ->

        @renderer = new Renderer('histogramImage')
        @undo = new UndoTracker(@renderer)

        # Lens state: @ior is the index of refraction for the lens being drawn
        # or placed; @placingLens is an in-progress ctrl-drag placement
        # (x0,y0 start). A placed lens is immutable -- it is never selected or
        # tuned after placement.
        @ior = 1.5
        @placingLens = null

        # Selection state: @selected is null or {type: 'segment'|'lens', index: n}
        @selected = null

        # First thing first, check compatibility. If we're good, hide the error message and show the help.
        # If not, bail out now.
        return unless @renderer.browserSupported()
        $('#notsupported').hide()
        $('#help').show()
        # Reveal the two-pane layout, then size the canvas to the now-visible
        # workspace. The Renderer constructor skipped resize() because the
        # columns were still display:none (zero dimensions); once fadeIn makes
        # them visible, run a real resize to set up the canvas and kick off the
        # initial trace.
        $('#leftColumn, #rightColumn').fadeIn(1000, () =>
            @renderer.resize()
            # The slider fill widths are value * innerWidth(). At setup time the
            # columns were still display:none (innerWidth()==0), so every orange
            # fill bar was set to 0px wide. Re-apply each slider's current value
            # now that the columns have real dimensions so the fills render.
            @refreshSliderFills())

        # ---- Collapsible sections ----
        # Click a section header to toggle its body. Start with all expanded.
        $('[data-section]').each (i, el) =>
            $(el).click (e) =>
                e.stopPropagation()
                @toggleSection($(el).data('section'))

        # ---- Exposure slider ----
        do (e = @exposureSlider = new HSlider $('#exposureSlider')) =>
            @setSliderValue(e, @renderer.exposure)
            e.valueChanged = (v) =>
                @renderer.setExposure(v)
                @showSliderValue(e, v.toFixed(2))
            e.beginChange = () => @undo.checkpoint()
            e.endChange = () => @updateLink()

        # ---- Light intensity slider ----
        do (li = @lightIntensitySlider = new HSlider $('#lightIntensitySlider')) =>
            @setSliderValue(li, @renderer.lightIntensity / 3.0, @renderer.lightIntensity.toFixed(2))
            li.valueChanged = (v) =>
                @renderer.setLightIntensity(v * 3.0)
                @showSliderValue(li, (v * 3.0).toFixed(2))
            li.beginChange = () => @undo.checkpoint()
            li.endChange = () => @updateLink()

        # ---- IOR slider ----
        do (i = @iorSlider = new HSlider $('#iorSlider')) =>
            @setSliderValue(i, @ior - 1.0)
            i.valueChanged = (v) =>
                @ior = 1.0 + v
                @showSliderValue(i, @ior.toFixed(2))
            i.beginChange = () => @undo.checkpoint()
            i.endChange = () =>
                @applyIorToTarget()
                @updateLink()

        # ---- Curvature slider ----
        fMin = -2500.0
        fMax = 2500.0
        fToSlider = (f) -> 0.5 + (f - 0.0) / (fMax - fMin) * 0.5
        sliderToF = (v) -> (v - 0.5) * (fMax - fMin)
        do (c = @curvatureSlider = new HSlider $('#curvatureSlider')) =>
            @curvature = 800.0
            @setSliderValue(c, fToSlider(@curvature), @curvature.toFixed(0))
            c.valueChanged = (v) =>
                @curvature = sliderToF(v)
                @showSliderValue(c, @curvature.toFixed(0))
            c.beginChange = () => @undo.checkpoint()
            c.endChange = () =>
                @applyCurvatureToTarget()
                @updateLink()

        @syncCurvatureSlider = (lens) ->
            if lens
                f = lens.f or 0
                @curvature = f
                @setSliderValue(@curvatureSlider, fToSlider(f), f.toFixed(0))

        # ---- Stats callback ----
        @renderer.callback = () =>
            stats = @renderer.getStats()
            $('#raysTraced').text(stats.raysTraced)
            $('#raySpeed').text(stats.raySpeed|0)
            $('#statFPS').text(stats.fps)
            $('#statRenderTime').text(stats.renderTimeMs)
            $('#statSegments').text(stats.segmentCount)
            $('#statLenses').text(stats.lensCount)

        # ---- Canvas interaction: draw, place lens, move light, select ----
        $('#histogramImage')
            .bind 'contextmenu', (e) =>
                e.preventDefault()
            .mousedown (e) =>
                e.preventDefault()
                return if @handlingTouch

                xy = @mouseXY e

                if e.shiftKey
                    # Shift-drag to move: reposition the selected light, or
                    # the nearest light if none is selected. If a segment or
                    # lens is selected, shift-drag moves that object instead.
                    @undo.checkpoint()
                    if @selected and @selected.type == 'light'
                        @movingLight = @selected.index
                        @renderer.moveLight xy, @selected.index
                        @renderer.clear()
                    else if @selected and (@selected.type == 'segment' or @selected.type == 'lens')
                        @movingObject = {type: @selected.type, index: @selected.index, startX: xy[0], startY: xy[1], ox: 0, oy: 0, lastDx: 0, lastDy: 0}
                        @renderer.clear()
                    else
                        # Find nearest light
                        bestIdx = -1
                        bestDist = Infinity
                        if @renderer.lights and @renderer.lights.length > 0
                            for i in [0...@renderer.lights.length]
                                light = @renderer.lights[i]
                                d = Math.sqrt((xy[0] - light.x)**2 + (xy[1] - light.y)**2)
                                if d < bestDist
                                    bestDist = d
                                    bestIdx = i
                        if bestIdx >= 0 and bestDist < 50
                            @movingLight = bestIdx
                            @renderer.moveLight xy, bestIdx
                            @renderer.clear()
                        else
                            @movingLight = 0
                            @renderer.moveLight xy, 0
                            @renderer.clear()

                else if e.ctrlKey
                    # Ctrl+drag: place a lens, created exactly like a line.
                    @undo.checkpoint()
                    @placingLens = {
                        x0: xy[0], y0: xy[1], x1: xy[0], y1: xy[1],
                        r: 12, f: @curvature, ior: @ior,
                        diffuse: @material[0].value,
                        reflective: @material[1].value,
                        transmissive: @material[2].value
                    }
                    @renderer.clear()
                    @renderer.redraw()

                else if e.altKey or @tabSelect
                    # Alt+click or Tab-hold: select an object without drawing.
                    # This lets the user select segments, lenses, and lights
                    # without accidentally starting a new wall.
                    @selectAt xy[0], xy[1]
                    @renderer.redraw()

                else
                    # Left button: try to select an existing object first.
                    # If nothing is hit, start drawing a wall.
                    @selectAt xy[0], xy[1]
                    if not @selected
                        @lineToolBegin e

            .bind 'touchstart', (e) =>
                e.preventDefault()
                @handlingTouch = true
                @lineToolBegin e.originalEvent.changedTouches[0]

            .bind 'touchmove', (e) =>
                return unless @handlingTouch
                if @drawingSegment
                    e.preventDefault()
                    @lineToolMove e.originalEvent.changedTouches[0]

            .bind 'touchend', (e) =>
                return unless @handlingTouch
                @handlingTouch = false
                if @drawingSegment
                    e.preventDefault()
                    @lineToolEnd e.originalEvent.changedTouches[0]

        $(window)
            .mouseup (e) =>
                return if @handlingTouch

                if @placingLens
                    @commitPlacement()

                if @drawingSegment
                    e.preventDefault()
                    @lineToolEnd e

                if @movingObject
                    e.preventDefault()
                    @updateLink()
                    @movingObject = null
                if @movingLight != null and @movingLight != false
                    e.preventDefault()
                    @updateLink()
                    @movingLight = false

            .mousemove (e) =>
                return if @handlingTouch

                xy = @mouseXY e

                if @placingLens
                    @placingLens.x1 = xy[0]
                    @placingLens.y1 = xy[1]
                    @renderer.previewLens = @placingLens
                    @renderer.clear()
                    @renderer.redraw()

                if @drawingSegment
                    e.preventDefault()
                    @lineToolMove e

                if @movingObject
                    dx = xy[0] - @movingObject.startX
                    dy = xy[1] - @movingObject.startY
                    @movingObject.ox = dx
                    @movingObject.oy = dy
                    deltaX = dx - @movingObject.lastDx
                    deltaY = dy - @movingObject.lastDy
                    @movingObject.lastDx = dx
                    @movingObject.lastDy = dy
                    if @movingObject.type == 'segment'
                        s = @renderer.segments[@movingObject.index]
                        if s
                            s.x0 += deltaX
                            s.y0 += deltaY
                            s.x1 += deltaX
                            s.y1 += deltaY
                    else if @movingObject.type == 'lens'
                        lens = @renderer.lenses[@movingObject.index]
                        if lens
                            lens.x0 += deltaX
                            lens.y0 += deltaY
                            lens.x1 += deltaX
                            lens.y1 += deltaY
                    @renderer.clear()
                    e.preventDefault()
                else if @movingLight != null and @movingLight != false
                    @renderer.moveLight xy, @movingLight
                    @renderer.clear()
                    e.preventDefault()

        # ---- Material sliders ----
        @material = [
            @initMaterialSlider('#diffuseSlider', 0.0),
            @initMaterialSlider('#reflectiveSlider', 0.0),
            @initMaterialSlider('#transmissiveSlider', 1.0),
        ]

        # ---- Light color picker ----
        do (input = $('#lightColorInput'), picker = $('#lightColorPicker')) =>
            @parseHexColor = (hex) ->
                m = /^#?([0-9a-fA-F]{6})$/.exec(String(hex).trim())
                return null unless m
                n = parseInt(m[1], 16)
                return [
                    ((n >> 16) & 255) / 255.0
                    ((n >> 8) & 255) / 255.0
                    (n & 255) / 255.0
                ]

            @rgbToHex = (rgb) ->
                hex = '#'
                for v in rgb
                    hex += ('00' + Math.round(Math.max(0, Math.min(1, v)) * 255).toString(16)).slice(-2)
                return hex

            @syncLightColorInput = =>
                hex = @rgbToHex(@renderer.lightColor)
                input.val(hex)
                picker.val(hex)

            @syncLightColorInput()

            commitLightColor = (hex) =>
                rgb = @parseHexColor(hex)
                return unless rgb
                @undo.checkpoint()
                # If a light is selected, update that specific light's color.
                # Otherwise, update the primary light via the renderer.
                if @selected and @selected.type == 'light'
                    light = @renderer.lights[@selected.index]
                    if light
                        light.color = [rgb[0], rgb[1], rgb[2]]
                        @renderer.clear()
                        @updateLink()
                        return
                @renderer.setLightColor(rgb)
                @syncLightColorInput()

            input.on 'change', => commitLightColor(input.val())
            input.on 'keydown', (e) =>
                if e.keyCode == 13
                    e.preventDefault()
                    input.trigger('change')
            input.on 'mousedown click', (e) -> e.stopPropagation()

            picker.on 'change', => commitLightColor(picker.val())
            picker.on 'mousedown click', (e) -> e.stopPropagation()

        # ---- Segment color picker (visible when a segment is selected) ----
        do (sInput = $('#segmentColorInput'), sPicker = $('#segmentColorPicker')) =>
            commitSegmentColor = (hex) =>
                rgb = @parseHexColor(hex)
                return unless rgb
                if @selected and @selected.type == 'segment'
                    seg = @renderer.segments[@selected.index]
                    return unless seg
                    @undo.checkpoint()
                    seg.color = [rgb[0], rgb[1], rgb[2]]
                    @renderer.clear()
                    @updateLink()

            sInput.on 'change', => commitSegmentColor(sInput.val())
            sInput.on 'keydown', (e) =>
                if e.keyCode == 13
                    e.preventDefault()
                    sInput.trigger('change')
            sInput.on 'mousedown click', (e) -> e.stopPropagation()

            sPicker.on 'change', => commitSegmentColor(sPicker.val())
            sPicker.on 'mousedown click', (e) -> e.stopPropagation()

            @syncSegmentColorInput = =>
                if @selected and @selected.type == 'segment'
                    seg = @renderer.segments[@selected.index]
                    if seg
                        hex = @rgbToHex(seg.color or [1.0, 1.0, 1.0])
                        sInput.val(hex)
                        sPicker.val(hex)
                        $('#segmentColorBox').show()
                else
                    $('#segmentColorBox').hide()

        # ---- Dispersion slider ----
        do (d = @dispersionSlider = new HSlider $('#dispersionSlider')) =>
            bandToSlider = (bc) -> (bc - 1) / 9.0
            sliderToBand = (v) -> Math.max(1, Math.min(10, Math.round(v * 9 + 1)))
            @setSliderValue(d, bandToSlider(@renderer.bandCount), @renderer.bandCount.toString())
            d.valueChanged = (v) =>
                @renderer.setDispersion(sliderToBand(v))
                @showSliderValue(d, sliderToBand(v).toString())
                @syncAccurateDispersionButton()
            d.beginChange = () => @undo.checkpoint()
            d.endChange = () => @updateLink()

        # ---- Accurate dispersion toggle ----
        @syncAccurateDispersionButton = =>
            btn = $('#accurateDispersionButton')
            if @renderer.bandCount > 1
                btn.show()
                if @renderer.accurateDispersion
                    btn.removeClass('ui-inactive').addClass('ui-active')
                else
                    btn.removeClass('ui-active').addClass('ui-inactive')
            else
                btn.hide()

        @syncAccurateDispersionButton()

        $('#accurateDispersionButton')
            .click (e) =>
                @undo.checkpoint()
                @renderer.setAccurateDispersion(!@renderer.accurateDispersion)
                @syncAccurateDispersionButton()

        # ---- Quality buttons ----
        @syncQualityButtons = =>
            level = @renderer.quality
            $('#qualityLowButton')
                .toggleClass('ui-active', level == 1)
                .toggleClass('ui-inactive', level != 1)
            $('#qualityMediumButton')
                .toggleClass('ui-active', level == 2)
                .toggleClass('ui-inactive', level != 2)
            $('#qualityHighButton')
                .toggleClass('ui-active', level == 3)
                .toggleClass('ui-inactive', level != 3)

        @syncQualityButtons()

        $('#qualityLowButton')
            .click () =>
                @undo.checkpoint()
                @renderer.setQuality(1)
                @syncQualityButtons()
                @updateLink()
        $('#qualityMediumButton')
            .click () =>
                @undo.checkpoint()
                @renderer.setQuality(2)
                @syncQualityButtons()
                @updateLink()
        $('#qualityHighButton')
            .click () =>
                @undo.checkpoint()
                @renderer.setQuality(3)
                @syncQualityButtons()
                @updateLink()

        # ---- Help overlay ----
        @syncHelpOverlay = (show) =>
            if show == null
                show = $('#helpOverlay').css('display') == 'none'
            $('#helpOverlay').toggle(show)

        $('#stats')
            .click () =>
                @syncHelpOverlay()

        # ---- Show segments on hover over undo/redo/clear ----
        $('.show-segments-on-hover')
            .mouseenter (e) =>
                @renderer.showSegments++
                @renderer.redraw()
            .mouseleave (e) =>
                @renderer.showSegments--
                @renderer.redraw()

        # ---- Clear button ----
        $('#clearButton').button()
            .click (e) =>
                return if !@renderer.segments.length and !@renderer.lenses.length and @renderer.isDefaultLightSource()
                @undo.checkpoint()
                @renderer.segments = []
                @renderer.lenses = []
                @renderer.setDefaultLightSource()
                @clearSelection()
                @renderer.clear()
                @updateLink()

        # ---- Undo / Redo ----
        $('#undoButton').button()
            .hotkey('ctrl+z')
            .hotkey('meta+z')
            .click (e) =>
                @undo.undo()
                @syncAllControls()
                @updateLink()

        $('#redoButton').button()
            .hotkey('ctrl+y')
            .hotkey('meta+shift+z')
            .click (e) =>
                @undo.redo()
                @syncAllControls()
                @updateLink()

        # ---- Duplicate / Delete selected ----
        $('#duplicateButton').button()
            .click () =>
                @duplicateSelected()

        $('#deleteButton').button()
            .click () =>
                @deleteSelected()

        # ---- New light button ----
        $('#newLightButton').button()
            .click () =>
                @undo.checkpoint()
                @renderer.lights = @renderer.lights or []
                @renderer.lights.push({
                    x: @renderer.width / 2 + (Math.random() - 0.5) * 100,
                    y: @renderer.height / 2 + (Math.random() - 0.5) * 100,
                    color: [1.0, 1.0, 1.0],
                    intensity: @renderer.lightIntensity,
                    name: null
                })
                @setSelected({type: 'light', index: @renderer.lights.length - 1})
                @renderer.clear()
                @updateLink()

        # ---- PNG export ----
        $('#pngButton').button()
            .click () =>
                dataUrl = @renderer.toDataURL('image/png')
                return unless dataUrl
                link = document.createElement('a')
                link.href = dataUrl.replace('image/png', 'image/octet-stream')
                link.download = 'zen-photon-garden.png'
                document.body.appendChild(link)
                link.click()
                document.body.removeChild(link)

        # ---- Fullscreen ----
        $('#fullscreenButton').button()
            .click () =>
                @toggleFullscreen()

        # ---- Keyboard shortcuts ----
        # Tab-hold sets @tabSelect, which makes mouse clicks select objects
        # instead of drawing. This lets the user select segments, lenses,
        # and lights without accidentally starting a new wall.
        @tabSelect = false
        $(document)
            .keydown (e) =>
                if e.keyCode == 9  # Tab
                    @tabSelect = true
                    e.preventDefault()
                    return
                return if e.target.tagName == 'INPUT'
                key = String.fromCharCode(e.keyCode).toLowerCase()
            if key == 'q'
                e.preventDefault()
                @undo.checkpoint()
                nextQuality = switch @renderer.quality
                    when 1 then 2
                    when 2 then 3
                    else 1
                @renderer.setQuality(nextQuality)
                @syncQualityButtons()
                @updateLink()
            else if key == 'h'
                e.preventDefault()
                @syncHelpOverlay()
            else if key == 'f'
                e.preventDefault()
                @toggleFullscreen()
            else if key == 'a'
                # Accurate dispersion toggle
                if @renderer.bandCount > 1
                    e.preventDefault()
                    @undo.checkpoint()
                    @renderer.setAccurateDispersion(!@renderer.accurateDispersion)
                    @syncAccurateDispersionButton()
            else if key == 'delete' or key == 'backspace'
                if @selected
                    e.preventDefault()
                    @deleteSelected()

        $(document)
            .keyup (e) =>
                if e.keyCode == 9  # Tab released
                    @tabSelect = false

        # ---- Load saved state ----
        saved = document.location.hash.replace('#', '')
        if saved
            try
                @renderer.setStateBlob(atob(saved))
                @syncAllControls()
            catch
                document.location.hash = ''
        @renderer.clear()

        if @renderer.segments.length or @renderer.lenses.length
            $('#help').hide()

        # Initial UI state
        @syncSelectionUI()
        @refreshObjectList()

    updateLink: ->
        document.location.hash = btoa @renderer.getStateBlob()

    toggleFullscreen: ->
        el = document.getElementById('workspace')
        if not document.fullscreenElement and not document.webkitFullscreenElement
            if el.requestFullscreen
                el.requestFullscreen()
            else if el.webkitRequestFullscreen
                el.webkitRequestFullscreen()
        else
            if document.exitFullscreen
                document.exitFullscreen()
            else if document.webkitExitFullscreen
                document.webkitExitFullscreen()

    mouseXY: (e) ->
        o = $(@renderer.canvas).offset()
        return [e.pageX - o.left, e.pageY - o.top]

    toggleSection: (id) ->
        $('[data-section="' + id + '"]').closest('.section').toggleClass('collapsed')

    # ---- Selection ----

    selectAt: (x, y) ->
        # Try to select a lens first (lenses are on top), then a light,
        # then a segment. Lights are point sources, so hit-test by distance.
        lens = @lensAt x, y
        if lens
            idx = @renderer.lenses.indexOf(lens)
            @setSelected({type: 'lens', index: idx}) if idx >= 0
            return

        # Hit-test lights: nearest light within 16px.
        if @renderer.lights and @renderer.lights.length > 0
            bestIdx = -1
            bestDist = 16
            for i in [0...@renderer.lights.length]
                light = @renderer.lights[i]
                d = Math.sqrt((x - light.x)**2 + (y - light.y)**2)
                if d < bestDist
                    bestDist = d
                    bestIdx = i
            if bestIdx >= 0
                @setSelected({type: 'light', index: bestIdx})
                return

        # Hit-test segments: check distance from point to segment line.
        for i in [0...@renderer.segments.length]
            s = @renderer.segments[i]
            if @pointToSegmentDist(x, y, s) < 6
                @setSelected({type: 'segment', index: i})
                return

        @clearSelection()

    setSelected: (sel) ->
        @selected = sel
        @renderer.selectedObject = sel
        @syncSelectionUI()
        @refreshObjectList()
        @renderer.redraw()

    clearSelection: ->
        @selected = null
        @renderer.selectedObject = null
        @syncSelectionUI()
        @refreshObjectList()
        @renderer.redraw()

    syncSelectionUI: ->
        if @selected
            $('#selectionActions').show()
            @syncSegmentColorInput()
            # Sync IOR/curvature/material sliders to the selected object
            if @selected.type == 'lens'
                lens = @renderer.lenses[@selected.index]
                if lens
                    @ior = lens.ior or 1.5
                    @setSliderValue(@iorSlider, @ior - 1.0, @ior.toFixed(2))
                    @syncCurvatureSlider(lens)
                    @syncMaterialSliders(lens.diffuse, lens.reflective, lens.transmissive)
            else if @selected.type == 'segment'
                seg = @renderer.segments[@selected.index]
                if seg
                    @ior = seg.ior or 1.5
                    @setSliderValue(@iorSlider, @ior - 1.0, @ior.toFixed(2))
                    @syncMaterialSliders(seg.diffuse, seg.reflective, seg.transmissive)
            else if @selected.type == 'light'
                # Sync light color and intensity to the selected light
                light = @renderer.lights[@selected.index]
                if light
                    @syncLightColorToSelected(light)
        else
            $('#selectionActions').hide()
            @syncSegmentColorInput()

    syncLightColorToSelected: (light) ->
        # When a light is selected, push its color into the light color input
        hex = @rgbToHex(light.color or [1.0, 1.0, 1.0])
        $('#lightColorInput').val(hex)
        $('#lightColorPicker').val(hex)

    syncMaterialSliders: (diff, refl, trans) ->
        @material[0].setValue(diff or 0)
        @showSliderValue(@material[0], (diff or 0).toFixed(2))
        @material[1].setValue(refl or 0)
        @showSliderValue(@material[1], (refl or 0).toFixed(2))
        @material[2].setValue(trans or 1)
        @showSliderValue(@material[2], (trans or 1).toFixed(2))

    # Apply the current IOR slider value to the selected object,
    # the placing lens, or the segment being drawn.
    applyIorToTarget: ->
        if @selected and @selected.type == 'lens'
            lens = @renderer.lenses[@selected.index]
            if lens
                lens.ior = @ior
                @renderer.clear()
                @renderer.redraw()
        else if @selected and @selected.type == 'segment'
            seg = @renderer.segments[@selected.index]
            if seg
                seg.ior = @ior
                @renderer.clear()
        else if @placingLens
            @placingLens.ior = @ior
            @renderer.clear()
            @renderer.redraw()
        else if @drawingSegment
            s = @renderer.segments[@renderer.segments.length - 1]
            if s
                s.ior = @ior
                @renderer.clear()

    # Apply the current curvature slider value to the selected lens,
    # the placing lens, or nothing (curvature only applies to lenses).
    applyCurvatureToTarget: ->
        if @selected and @selected.type == 'lens'
            lens = @renderer.lenses[@selected.index]
            if lens
                lens.f = @curvature
                @renderer.clear()
                @renderer.redraw()
        else if @placingLens
            @placingLens.f = @curvature
            @renderer.clear()
            @renderer.redraw()

    deleteSelected: ->
        return unless @selected
        @undo.checkpoint()
        if @selected.type == 'lens'
            @renderer.lenses.splice(@selected.index, 1)
        else if @selected.type == 'segment'
            @renderer.segments.splice(@selected.index, 1)
        else if @selected.type == 'light'
            @renderer.lights.splice(@selected.index, 1)
            # If we deleted the primary light, reset lightX/lightY to default
            if @renderer.lights.length == 0
                @renderer.setDefaultLightSource()
        @clearSelection()
        @renderer.clear()
        @renderer.redraw()
        @updateLink()

    duplicateSelected: ->
        return unless @selected
        @undo.checkpoint()
        if @selected.type == 'lens'
            lens = @renderer.lenses[@selected.index]
            newLens = {
                x0: lens.x0, y0: lens.y0, x1: lens.x1, y1: lens.y1,
                r: lens.r, f: lens.f, ior: lens.ior,
                diffuse: lens.diffuse, reflective: lens.reflective, transmissive: lens.transmissive,
                name: @duplicateName(lens.name, 'Lens')
            }
            @renderer.lenses.push(newLens)
            @setSelected({type: 'lens', index: @renderer.lenses.length - 1})
        else if @selected.type == 'segment'
            seg = @renderer.segments[@selected.index]
            newSeg = new Segment(seg.x0, seg.y0, seg.x1, seg.y1,
                seg.diffuse, seg.reflective, seg.transmissive, seg.ior,
                seg.color or [1.0, 1.0, 1.0], @duplicateName(seg.name, 'Wall'))
            @renderer.segments.push(newSeg)
            @setSelected({type: 'segment', index: @renderer.segments.length - 1})
        else if @selected.type == 'light'
            light = @renderer.lights[@selected.index]
            newLight = {
                x: light.x + 20, y: light.y + 20,
                color: (light.color or [1.0, 1.0, 1.0]).slice(),
                intensity: light.intensity or @renderer.lightIntensity,
                name: @duplicateName(light.name, 'Light')
            }
            @renderer.lights.push(newLight)
            @setSelected({type: 'light', index: @renderer.lights.length - 1})
        @renderer.clear()
        @renderer.redraw()
        @updateLink()

    # ---- Object list panel ----

    refreshObjectList: ->
        container = $('#objectList')
        container.empty()
        items = []

        for i in [0...@renderer.segments.length]
            s = @renderer.segments[i]
            items.push({type: 'segment', index: i, label: 'Wall ' + (i + 1), obj: s})

        for i in [0...@renderer.lenses.length]
            l = @renderer.lenses[i]
            items.push({type: 'lens', index: i, label: 'Lens ' + (i + 1), obj: l})

        for i in [0...(@renderer.lights ? []).length]
            light = @renderer.lights[i]
            items.push({type: 'light', index: i, label: 'Light ' + (i + 1), obj: light})

        if items.length == 0
            container.append('<div class="obj-empty">No objects yet</div>')
            return

        for item in items
            div = $('<div class="obj-item"></div>')
            if @selected and @selected.type == item.type and @selected.index == item.index
                div.addClass('selected')

            displayName = item.obj.name or item.label
            labelSpan = $('<span class="obj-label" title="Double-click to rename"></span>').text(displayName)

            # Double-click to rename inline
            labelSpan.dblclick (e) =>
                e.stopPropagation()
                @beginRename(div, item)

            div.append(labelSpan)

            actions = $('<span class="obj-actions"></span>')
            dupBtn = $('<button class="obj-action-btn" title="Duplicate">⧉</button>')
            delBtn = $('<button class="obj-action-btn" title="Delete">✕</button>')

            dupBtn.click (e) =>
                e.stopPropagation()
                @selected = {type: item.type, index: item.index}
                @duplicateSelected()

            delBtn.click (e) =>
                e.stopPropagation()
                @selected = {type: item.type, index: item.index}
                @deleteSelected()

            actions.append(dupBtn, delBtn)
            div.append(actions)

            div.click =>
                @selected = {type: item.type, index: item.index}
                @syncSelectionUI()
                @refreshObjectList()

            container.append(div)

    beginRename: (div, item) ->
        labelSpan = div.find('.obj-label')
        originalText = labelSpan.text()
        $('<input class="obj-rename-input" type="text" />')
            .val(originalText)
            .insertAfter(labelSpan)
        labelSpan.hide()
        input = div.find('.obj-rename-input')
        input.focus()
        input.select()

        committed = false
        commit = (cancel) =>
            return if committed
            committed = true
            newName = input.val().trim()
            if not cancel and newName and newName != originalText
                @renameObject(item, newName)
            else
                @refreshObjectList()

        input.keydown (e) =>
            if e.keyCode == 13  # Enter
                e.preventDefault()
                commit(false)
            else if e.keyCode == 27  # Escape
                e.preventDefault()
                commit(true)

        input.blur =>
            commit(false)

    renameObject: (item, newName) ->
        # Reject if the name is already used by another object in the list.
        existing = @findNamedObject(newName)
        if existing and (existing.type != item.type or existing.index != item.index)
            # Name already in use — keep the old name (do nothing).
            @refreshObjectList()
            return

        @undo.checkpoint()
        @renderer.clear()
        if item.type == 'segment'
            @renderer.segments[item.index].name = newName
        else if item.type == 'lens'
            @renderer.lenses[item.index].name = newName
        else if item.type == 'light'
            @renderer.lights[item.index].name = newName
        @updateLink()
        @refreshObjectList()

    findNamedObject: (name) ->
        # Returns the first object (segment, lens, or light) whose custom name
        # matches the given name, or null if none found.
        for i in [0...@renderer.segments.length]
            s = @renderer.segments[i]
            return {type: 'segment', index: i} if s.name == name
        for i in [0...@renderer.lenses.length]
            l = @renderer.lenses[i]
            return {type: 'lens', index: i} if l.name == name
        for i in [0...(@renderer.lights ? []).length]
            light = @renderer.lights[i]
            return {type: 'light', index: i} if light.name == name
        return null

    duplicateName: (name, defaultPrefix) ->
        # Returns a name for a duplicate: if the original has a custom name,
        # try "Name (copy)", then "Name (copy 2)", etc. Otherwise use default.
        if not name
            return null
        base = name + ' (copy)'
        candidate = base
        n = 2
        while @findNamedObject(candidate)
            candidate = name + ' (copy ' + n + ')'
            n++
        return candidate

    # ---- Hit testing ----

    lensAt: (x, y) ->
        for lens in @renderer.lenses
            dx = lens.x1 - lens.x0
            dy = lens.y1 - lens.y0
            L = Math.sqrt(dx*dx + dy*dy)
            continue if L <= 0
            cx = (lens.x0 + lens.x1) * 0.5
            cy = (lens.y0 + lens.y1) * 0.5
            cos = dx / L; sin = dy / L
            lx = (x - cx)*cos + (y - cy)*sin
            ly = -(x - cx)*sin + (y - cy)*cos
            h = L * 0.5
            r = lens.r or 0
            f = lens.f or 0
            t = Math.min(5.0, Math.abs(f) / 500.0)
            if f >= 0
                tt = Math.min(Math.max(r*t, 0.5), h)
                if Math.abs(lx) <= h + r and Math.abs(ly) <= tt + r
                    return lens
            else
                a = Math.min(Math.max(r*t, 1.0), h)
                if Math.abs(lx) <= h + r and Math.abs(ly) <= a + r
                    return lens
        return null

    pointToSegmentDist: (px, py, s) ->
        dx = s.x1 - s.x0
        dy = s.y1 - s.y0
        lenSq = dx*dx + dy*dy
        if lenSq == 0
            return Math.sqrt((px - s.x0)**2 + (py - s.y0)**2)
        t = Math.max(0, Math.min(1, ((px - s.x0)*dx + (py - s.y0)*dy) / lenSq))
        closestX = s.x0 + t * dx
        closestY = s.y0 + t * dy
        return Math.sqrt((px - closestX)**2 + (py - closestY)**2)

    # ---- Drawing tools ----

    commitPlacement: ->
        @renderer.lenses.push({
            x0: @placingLens.x0,
            y0: @placingLens.y0,
            x1: @placingLens.x1,
            y1: @placingLens.y1,
            r: @placingLens.r,
            f: @placingLens.f,
            ior: @placingLens.ior,
            diffuse: @placingLens.diffuse,
            reflective: @placingLens.reflective,
            transmissive: @placingLens.transmissive,
            name: null
        })
        @renderer.previewLens = null
        @placingLens = null
        @renderer.clear()
        @updateLink()

    lineToolBegin: (e) ->
        $('#help').fadeOut(2000)
        @undo.checkpoint()

        [x, y] = @mouseXY e
        segColor = [1.0, 1.0, 1.0]
        if @selected and @selected.type == 'segment'
            segColor = @renderer.segments[@selected.index].color or [1.0, 1.0, 1.0]
        @renderer.segments.push(new Segment(x, y, x, y,
            @material[0].value, @material[1].value, @material[2].value, @ior, segColor))

        @drawingSegment = true
        @renderer.showSegments++
        @renderer.redraw()

    lineToolMove: (e) ->
        s = @renderer.segments[@renderer.segments.length - 1]
        [s.x1, s.y1] = @mouseXY e

        @renderer.clear()
        @renderer.redraw()

    lineToolEnd: (e) ->
        @renderer.trimSegments()
        @renderer.showSegments--
        @renderer.redraw()
        @updateLink()
        @drawingSegment = false

    # ---- Slider helpers ----

    setSliderValue: (slider, value, display) ->
        slider.setValue(value)
        text = if display != null then display else value.toFixed(2)
        slider.button.find('.slider-val').text(text)

    showSliderValue: (slider, text) ->
        slider.button.find('.slider-val').text(text)

    refreshSliderFills: () ->
        @setSliderValue(@exposureSlider, @renderer.exposure)
        @setSliderValue(@lightIntensitySlider, @renderer.lightIntensity / 3.0, @renderer.lightIntensity.toFixed(2))
        @setSliderValue(@dispersionSlider, (@renderer.bandCount - 1) / 9.0, @renderer.bandCount.toString())
        @syncAccurateDispersionButton()
        @setSliderValue(@iorSlider, @ior - 1.0)
        @setSliderValue(@curvatureSlider, 0.5 + (@curvature / 5000.0) * 0.5)
        for m in @material
            m.setValue(m.value)
            @showSliderValue(m, m.value.toFixed(2))

    # Sync all UI controls from the renderer's current state.
    # Used after undo/redo and loading a saved link.
    syncAllControls: ->
        @setSliderValue(@exposureSlider, @renderer.exposure)
        @setSliderValue(@lightIntensitySlider, @renderer.lightIntensity / 3.0, @renderer.lightIntensity.toFixed(2))
        @syncLightColorInput()
        @setSliderValue(@dispersionSlider, (@renderer.bandCount - 1) / 9.0, @renderer.bandCount.toString())
        @syncAccurateDispersionButton()
        @syncQualityButtons()
        @clearSelection()
        if @renderer.lenses.length
            @syncCurvatureSlider(@renderer.lenses[0])
        @refreshObjectList()

    initMaterialSlider: (sel, defaultValue) ->
        widget = new HSlider $(sel)
        widget.setValue(defaultValue)
        @showSliderValue(widget, defaultValue.toFixed(2))

        widget.valueChanged = (v) =>
            @showSliderValue(widget, v.toFixed(2))
            total = 0
            for m in @material
                total += m.value

            if total > 1
                for m in @material
                    continue if m == widget
                    if v == 1
                        m.setValue(0)
                        @showSliderValue(m, '0.00')
                    else
                        nv = m.value * (1 - v) / (total - v)
                        m.setValue(nv)
                        @showSliderValue(m, nv.toFixed(2))

        widget.beginChange = () => @undo.checkpoint()
        widget.endChange = () =>
            if @selected and @selected.type == 'lens'
                lens = @renderer.lenses[@selected.index]
                if lens
                    lens.diffuse = @material[0].value
                    lens.reflective = @material[1].value
                    lens.transmissive = @material[2].value
                    @renderer.clear()
                    @renderer.redraw()
                    @updateLink()
            else if @selected and @selected.type == 'segment'
                seg = @renderer.segments[@selected.index]
                if seg
                    seg.diffuse = @material[0].value
                    seg.reflective = @material[1].value
                    seg.transmissive = @material[2].value
                    @renderer.clear()
                    @updateLink()
            else if @placingLens
                @placingLens.diffuse = @material[0].value
                @placingLens.reflective = @material[1].value
                @placingLens.transmissive = @material[2].value
                @renderer.clear()
                @renderer.redraw()
                @updateLink()

        return widget
