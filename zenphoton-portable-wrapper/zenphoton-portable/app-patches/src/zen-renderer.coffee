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

class Segment
    # @ior is the index of refraction. It only has an optical effect when the
    # segment is transmissive (the worker refracts on the transmissive branch).
    # Default 1.5 matches the IOR slider's midpoint; 1.0 would mean no bending.
    # @color is the segment's RGB tint [0,1]. White (default) means no tint;
    # colored segments tint the light that scatters off or passes through them.
    constructor: (@x0, @y0, @x1, @y1, @diffuse, @reflective, @transmissive, @ior = 1.5, @color = [1.0, 1.0, 1.0], @name = null) ->

    length: ->
        dx = @x1 - @x0
        dy = @y1 - @y0
        return Math.sqrt(dx*dx + dy*dy)


class Renderer
    # Frontend for running raytracing work on several worker threads, and plotting
    # the results on a Canvas. Uses worker threads for everything.

    # How many threads to use? Performance will suffer if this is higher than the
    # actual number of CPU cores available, and we'll be underutilizing the CPU if it's lower.
    # Aside from tuning this based on runtime profiling, there's not much we can do. Currently
    # hardcoding to 2 as a conservative default.

    kNumBatchWorkers = 2

    # Performance constants for scaling batch sizes. Batch sizes are specified as an expected
    # rendering duration or expected frame rate. This is scaled by the actual peak rendering
    # speed to yield number of rays per batch.

    kInteractiveTargetFPS = 60      # Rough target in FPS for interactive raytracing
    kMinBatchRays = 100             # Below this, the ratio of work to overhead is terrible.
    kMinBatchSeconds = 0.1          # Smallest batch workload, in estimated seconds
    kMaxBatchSeconds = 4.0          # Longest batch workload, in estimated seconds
    kBatchSizeFactor = 0.1          # Scale factor for total rays traced -> batch size

    # Quality levels: 1 = low, 2 = medium, 3 = high. Each level scales the
    # batch ray count and interactive target FPS. Lower quality = faster but
    # coarser rendering; higher quality = slower but smoother.
    kQualityFactors = [0.3, 1.0, 2.5]

    callback: () ->

    constructor: (canvasId) ->
        @canvas = document.getElementById(canvasId)
        @canvas.addEventListener('resize', (e) => @resize())
        # Also react to window-level resizes so the canvas keeps filling the
        # window as it is resized or maximized (dynamic sizing).
        window.addEventListener('resize', (e) => @resize())
        # Entering/leaving fullscreen can fire the window 'resize' event before
        # the layout has settled, leaving the canvas backing store at stale
        # dimensions and stretching the rendered scene. Re-run resize() on
        # fullscreen transitions (and once more after layout, via rAF) so the
        # canvas always matches the workspace size.
        fullscreenChange = ->
            requestAnimationFrame => @resize()
        document.addEventListener('fullscreenchange', fullscreenChange)
        document.addEventListener('webkitfullscreenchange', fullscreenChange)

        # We create one 'interactive' worker (where we do accumulation and merges).
        # All other workers are 'batch' workers, which perform bulk background rendering.

        @chooseWorker()
        @interactive = @newWorker()
        @batch = (@newWorker() for i in [1 .. kNumBatchWorkers] by 1)

        # Cookies for keeping track of in-flight changes while rendering
        @latestCookie = 1

        # Realistic but conservative speed estimate;
        # this determines how fast the batch size will initially ramp up.
        @speedEstimate = 5000

        @segments = []
        @lenses = []
        @previewLens = null
        @exposure = 0.5
        @running = false
        @showSegments = 0

        # Initialize the light source to null so resize()'s `@lightX == null`
        # check (compiled as === null) is true on the first call. Without this,
        # @lightX is undefined, undefined === null is false, and resize() takes
        # the moveLight([undefined, undefined]) branch, producing NaN light
        # coordinates and a black canvas with no light.
        @lightX = null
        @lightY = null

        # Multiple light sources. Each light is {x, y, color, intensity}.
        # The primary light (index 0) mirrors @lightX/@lightY/@lightColor/
        # @lightIntensity for backward compatibility with the single-light UI.
        @lights = []

        # Selection highlight: the currently selected object, or null.
        # {type: 'segment'|'lens'|'light', index: n} — used by redraw() to
        # draw a highlight outline over the selected object.
        @selectedObject = null

        # Light source color (RGB in [0,1]) and the dispersion band count.
        # Default to white light with 6 bands (full rainbow) so the spectrum
        # is visible through lenses on load. bandCount=1 keeps a single
        # shared IOR (light still refracts/bends, but does not split into a
        # spectrum). Refraction/Snell's law is always active.
        @lightColor = [1.0, 1.0, 1.0]
        @bandCount = 6
        # Light intensity: multiplies the source brightness, independent of
        # exposure. 1.0 = normal; values below darken, above brighten.
        @lightIntensity = 1.0
        # Accurate dispersion: when on, adjacent band display colors are
        # blended so the dispersed light appears as a smooth gradient rather
        # than distinct stripes. Only active when bandCount > 1.
        @accurateDispersion = true

        # Render quality: 1 = low, 2 = medium, 3 = high. Scales the number
        # of rays per batch and the interactive target FPS.
        @quality = 2

        # Stats tracking: render timing for the stats panel.
        @lastRenderTimeMs = 0
        @lastFPS = 0
        @lastRenderTimestamp = 0

        @resize()

    browserSupported: ->
        # Does this browser have the features we need?

        # Canvas
        return false unless @canvas   
        return false unless @canvas.getContext
        return false unless @canvas.getContext('2d')

        # Web Workers
        return false unless Worker

        # Typed Arrays
        return false unless Uint8ClampedArray
        return false unless Uint32Array

        # Good to go!
        return true

    trimSegments: ->
        # Remove any very small segments from the end of our list

        while @segments.length
            s = @segments.pop()
            if s.length() > 0.1
                @segments.push(s)
                return
        return

    chooseWorker: ->
        # Choose a variant of our worker implementation.
        #
        # The asm.js worker was historically faster on Chrome, but asm.js is no
        # longer supported by modern V8/Chromium (it runs as plain, unoptimized
        # JavaScript), so the asm.js worker no longer gives a speed advantage and
        # only adds a second code path to maintain. Always use the plain JavaScript
        # worker; lens optics live in exactly one place.
        @workerURI = 'rayworker.js'

    newWorker: ->
        w = new Worker(@workerURI)
        w._numPending = 0
        w._cookie = 0
        # Surface worker errors to the console. Without this, an exception in
        # the worker silently terminates it, producing a black screen with no
        # render response -- the same symptom as a render that never completes.
        w.addEventListener 'error', (event) =>
            console.error('Worker error:', event.message, event.filename, event.lineno, event.colno)
        w.addEventListener 'message', (event) =>
            w = event.target
            msg = event.data

            # Worker posted an error (from the try/catch in onmessage).
            if msg.job == 'error'
                console.error('Worker job error:', msg.error, msg.stack)
                w._numPending--
                return

            # The worker just finished something!
            w._numPending--
            w._cookie = msg.cookie

            if msg.job == 'render' or msg.job == 'firstTrace'
                # An image is done rendering. Store it, and notify the UI.

                @raysTraced = msg.raysTraced
                @pixelImage.data.set new Uint8ClampedArray msg.pixels
                @updateSpeedEstimate()

                # Track render time and FPS for the stats panel.
                now = Date.now()
                @lastRenderTimeMs = now - @lastRenderTimestamp if @lastRenderTimestamp
                @lastRenderTimestamp = now
                if @lastRenderTimeMs > 0
                    @lastFPS = Math.round(1000 / @lastRenderTimeMs)

                # Redraw the canvas and update our UI.
                @redraw()
                @callback()

            else if msg.job == 'trace'

                # Another thread finished tracing. Send the results to the interactive thread's accumulator,
                # and ask for an async render so we can see the results. Transfer ownership of the temporary
                # per-band count buffers, so we can send them from rendering thread to interactive thread
                # without copying it. msg.counts is an array of ArrayBuffers (one per active band); pass it
                # directly as the transfer list (not [msg.counts], which would wrap the array and is not a
                # valid transferable, causing postMessage to throw and batch results to never accumulate).

                @interactive.postMessage($.extend(msg, {'job': 'accumulate'}), msg.counts)
                @asyncRender()

            # Can we begin a firstTrace now?
            if @interactive._numPending == 0 and @interactive._cookie < @latestCookie
                @firstTrace()

            # Any async rendering to do?
            if @interactive._numPending == 0 and @needAsyncRender
                @asyncRender()

            # Can we start any new batch jobs? We only run new batch jobs if the interactive worker is idle.
            # This is lower priority than the above tasks; if we start an async render, for example, no batch jobs
            # will start until that completes.

            if @interactive._numPending == 0
                @startBatchJobs()

        return w

    stop: ->
        @running = false

    start: ->
        @running = true

    resize: ->
        # Set up our canvas
        @width = @canvas.clientWidth
        @height = @canvas.clientHeight

        # The canvas lives inside #rightColumn, which is display:none until the
        # UI is revealed by the constructor (fadeIn). With a hidden canvas the
        # client dimensions are 0, and getImageData(0, 0, 0, 0) throws an
        # IndexSizeError that would abort the Renderer constructor and leave a
        # blank screen. Defer the real canvas setup until the column is visible;
        # the UI re-calls resize() right after revealing the columns.
        return if @width == 0 or @height == 0

        @canvas.width = @width
        @canvas.height = @height
        @ctx = @canvas.getContext('2d')

        # Create an ImageData that we'll use to transfer pixels back to the canvas
        @pixelImage = @ctx.getImageData(0, 0, @width, @height)

        # Keep the light where it is (clamped into the new bounds) so resizing
        # the window doesn't yank it back to the center. On a fresh start this
        # is equivalent to centering it.
        if @lightX == null
            @setDefaultLightSource()
        else
            @moveLight([@lightX, @lightY])

        @setDefaultWalls()

        # The worker's accumulator is sized to the canvas, so a resize requires
        # a fresh trace at the new dimensions. The cookie mechanism discards any
        # in-flight trace from the old size.
        @clear()

    setDefaultLightSource: ->
        @lightX = @width / 2
        @lightY = @height / 2
        @lights = [{x: @lightX, y: @lightY, color: @lightColor, intensity: @lightIntensity, name: null}]

    isDefaultLightSource: ->
        return @lightX == @width / 2 and @lightY == @height / 2

    moveLight: (xy, lightIndex) ->
        i = lightIndex or 0
        @lightX = Math.min( @width - 2, Math.max( 1, xy[0] ))
        @lightY = Math.min( @height - 2, Math.max( 1, xy[1] ))
        if @lights.length > i
            @lights[i].x = @lightX
            @lights[i].y = @lightY

    setDefaultWalls: ->
        @walls = [
            new Segment(0, 0, @width-1, 0, 0,0,0),
            new Segment(0, 0, 0, @height-1, 0,0,0),
            new Segment(@width-1, @height-1, @width-1, 0, 0,0,0),
            new Segment(@width-1, @height-1, 0, @height-1, 0,0,0),
        ]

    sceneMessage: (args) ->
        return $.extend args,
            width: @width
            height: @height
            lightX: @lightX
            lightY: @lightY
            exposure: @exposure
            lightColor: @lightColor
            lightIntensity: @lightIntensity
            lights: @lights
            bandCount: @bandCount
            accurateDispersion: @accurateDispersion
            segments: @walls.concat(@segments)
            lenses: @lenses
            cookie: @latestCookie

    startBatchJobs: ->
        # Start longer-running batch rendering jobs on worker threads that are idle.

        # Scale batches of work so they get longer after the image has settled.
        # No band-count multiplier here: the worker traces one path per active
        # band per ray, and the luminance normalization in the worker already
        # conserves total brightness regardless of how many rays are cast.
        # Multiplying numRays by the band count would make each batch
        # bandCount^2 times the work (bandCount x the rays, bandCount x the
        # work per ray), corrupting the speedEstimate feedback loop and stalling
        # the progressive fill-in -- batches grow ever larger and take ever
        # longer, so the image never fills in gradually.
        # Quality level scales the batch ray count, so higher quality gets
        # longer batches (more rays per batch) and lower quality gets shorter
        # batches for faster interactive updates.
        qf = kQualityFactors[@quality - 1]
        numRays = 0 | Math.min(kMaxBatchSeconds * @speedEstimate * qf,
                      Math.max(kMinBatchRays * qf,
                      Math.max(kMinBatchSeconds * @speedEstimate * qf, @raysTraced * kBatchSizeFactor * qf)))

        for w in @batch
            continue if w._numPending
            w._numPending++
            w.postMessage @sceneMessage
                job: 'trace'
                numRays: numRays

    clear: ->
        # Clear the histogram, and start rendering an updated version of our scene
        # in a small interactive batch. This will get our 'interactive' worker onto
        # the latest cookie and reset its histogram. This can take some time, so if
        # the worker is already busy we'll defer this until it becomes idle. This is
        # important to prevent interactive udpates from piling up.

        # Don't start a trace before the scene is set up. resize() (deferred until
        # the UI is visible) sets @walls and the canvas; until then, posting a
        # trace would throw inside sceneMessage() (which reads @walls) -- but
        # firstTrace() has already incremented the interactive worker's
        # _numPending, so the throw leaves it incremented-but-unsatisfied. That
        # permanently blocks every later clear()/asyncRender(), producing a blank
        # canvas with no light, no drawing, and no slider response. Bail out early
        # so no message is sent and _numPending stays 0.
        return unless @walls

        @latestCookie++
        @startTime = new Date

        # Start working immediately?
        if @interactive._numPending == 0
            @firstTrace()

    firstTrace: ->
        # Begin the first trace on a new scene. This should be performed when
        # the interactive worker's cookie is out of date.

        # No scene to trace until resize() has set up the walls/canvas. Guard
        # here (not just in clear()) so a call before the scene exists can never
        # increment _numPending and then throw in sceneMessage(), which would
        # leave the worker permanently busy.
        return unless @walls

        # Scale our batch size to hit a target interactive frame rate. No
        # band-count multiplier: the worker traces one path per active band per
        # ray and normalizes luminance, so the base count is correct. A
        # multiplier would make the first frame bandCount^2 times the work and
        # stall interactivity. Quality level scales the ray count.
        qf = kQualityFactors[@quality - 1]
        numRays = 0 | Math.max(kMinBatchRays * qf, (@speedEstimate / kInteractiveTargetFPS) * qf)

        @interactive._numPending++
        @interactive.postMessage @sceneMessage
            job: 'firstTrace'
            numRays: numRays

    asyncRender: ->
        # Request an asynchronous rendering update, either immediately or once
        # the interactive thread becomes idle.

        # Same guard as firstTrace: never post a scene message before the scene
        # (walls) exists, or the throw in sceneMessage would strand _numPending.
        return unless @walls

        if @interactive._numPending == 0
            @interactive._numPending++
            @interactive.postMessage @sceneMessage
                job: 'render'
            @needAsyncRender = false
        else
            @needAsyncRender = true

    setExposure: (e) ->
        @exposure = e
        @asyncRender()

    setLightColor: (rgb) ->
        # Set the light's RGB color (array of three floats in [0,1]). The band
        # decomposition depends on the color, so the per-band histograms are
        # invalid and must be rebuilt -- a full re-trace (clear) is required.
        @lightColor = [rgb[0], rgb[1], rgb[2]]
        @clear()

    setLightIntensity: (v) ->
        # Set the light's intensity multiplier (0 to ~3.0). Unlike exposure,
        # which applies a post-render tone curve, this scales the source
        # brightness at ray-generation time, so the spectral band
        # decomposition is affected proportionally.
        @lightIntensity = Math.max(0, Math.min(3.0, v))
        @clear()

    setDispersion: (bandCount) ->
        # Set the number of spectral bands (1-10). With bandCount > 1 each
        # spectral band refracts at its own wavelength-dependent IOR (a
        # rainbow through lenses); bandCount=1 shares the base IOR for all
        # light (still bends, color preserved). Either way the ray paths
        # change, so re-trace.
        if bandCount < 1
            bandCount = 1
        else if bandCount > 10
            bandCount = 10
        @bandCount = bandCount
        @clear()

    setAccurateDispersion: (enabled) ->
        # Toggle accurate dispersion: when on, adjacent band display colors
        # are blended so dispersed light appears as a smooth gradient rather
        # than distinct stripes. Only has an effect when bandCount > 1.
        # The ray paths don't change (only display colors), but the histogram
        # colors are different, so a re-trace is needed.
        @accurateDispersion = !!enabled
        @clear()

    setQuality: (level) ->
        # Set render quality (1 = low, 2 = medium, 3 = high). Scales the
        # number of rays per batch and the interactive target FPS. Lower
        # quality renders faster but coarser; higher quality is slower but
        # smoother. A re-trace is needed since the ray count changes.
        if level < 1
            level = 1
        else if level > 3
            level = 3
        @quality = level
        @clear()

    getStats: ->
        # Return a snapshot of current rendering statistics for the UI stats
        # panel. Rays traced and speed are always meaningful; render time and
        # FPS are 0 until the first render completes.
        return {
            raysTraced: @raysTraced
            raySpeed: @raysPerSecond()
            renderTimeMs: @lastRenderTimeMs
            fps: @lastFPS
            segmentCount: @segments.length
            lensCount: @lenses.length
            quality: @quality
        }

    toDataURL: (mime) ->
        # Return rendered image data

        # Canvas context only exists after resize() has run (deferred until the
        # UI is visible). If called before that, there is no rendered image to
        # export; bail out instead of throwing on undefined @ctx.
        return unless @ctx

        @ctx.putImageData(@pixelImage, 0, 0)
        return @canvas.toDataURL(mime)

    redraw: ->
        # Image data, as computed by our interactive worker

        # The canvas context and pixel buffer are only created by resize(),
        # which is deferred until the UI is visible (the columns start
        # display:none). redraw() is called from mouse/touch handlers and the
        # worker message loop, all of which require a visible canvas, but guard
        # here anyway so a call before resize() can never throw on undefined
        # @ctx or @pixelImage.
        return unless @ctx

        @ctx.putImageData(@pixelImage, 0, 0)

        # Draw lines over each segment in our scene
        if @showSegments
            @ctx.strokeStyle = '#ff8'
            @ctx.lineWidth = 3
            for s in @segments
                @ctx.beginPath()
                @ctx.moveTo(s.x0, s.y0)
                @ctx.lineTo(s.x1, s.y1)
                @ctx.stroke()

        # Draw lens bodies as clear glass: no border, no material color. The
        # lens is visible only through its faint neutral glass tint, and the
        # material is conveyed by the light (reflection/scatter/transmission),
        # not by color.
        #
        # Curvature is shown by the body shape, since a plain circle cannot
        # distinguish a converging lens from a diverging one: a convex lens
        # (f>0) is a solid filled circle (thick middle), a concave lens (f<0)
        # is a ring (hollow, caved-in middle). The light bending through each
        # lens is already drawn in the histogram (entry/exit segments), so the
        # optical curvature is visible alongside the shape.
        for lens in @lenses
            @drawLensBody lens

        # In-progress placement preview (drawn while dragging to create a new
        # lens, before it is committed to the scene). This is a transient
        # placement aid, not a committed lens, so it keeps a subtle stroke.
        if @previewLens
            @drawLensBody @previewLens, stroke: true

        # Draw a highlight outline over the currently selected object so the
        # user can see which object is selected. Segments get a thick orange
        # stroke; lenses get a dashed orange outline; lights get a glowing
        # ring at their position.
        if @selectedObject
            if @selectedObject.type == 'segment'
                s = @segments[@selectedObject.index]
                if s
                    @ctx.strokeStyle = '#ff6600'
                    @ctx.lineWidth = 4
                    @ctx.beginPath()
                    @ctx.moveTo(s.x0, s.y0)
                    @ctx.lineTo(s.x1, s.y1)
                    @ctx.stroke()
            else if @selectedObject.type == 'lens'
                lens = @lenses[@selectedObject.index]
                if lens
                    @ctx.strokeStyle = '#ff6600'
                    @ctx.lineWidth = 3
                    @ctx.setLineDash([6, 4])
                    @drawLensBody lens, stroke: true
                    @ctx.setLineDash([])
            else if @selectedObject.type == 'light'
                light = @lights[@selectedObject.index]
                if light
                    @ctx.strokeStyle = '#ff6600'
                    @ctx.lineWidth = 2
                    @ctx.beginPath()
                    @ctx.arc(light.x, light.y, 14, 0, Math.PI * 2)
                    @ctx.stroke()
                    @ctx.beginPath()
                    @ctx.arc(light.x, light.y, 6, 0, Math.PI * 2)
                    @ctx.stroke()

    drawLensBody: (lens, opts = {}) ->
        # Draw the lens as a clear-glass body with no border and no material
        # color (the material is shown by the light, not by color). The shape
        # encodes the curvature (signed sag) so it is readable at a glance.
        #
        # The lens is a body with two spherical surfaces ALONG the optical
        # axis: a front (entry) surface and a back (exit) surface. The
        # aperture (diameter) is PERPENDICULAR to the axis. Light traveling
        # along the axis refracts through both surfaces via Snell's law; the
        # surface sag + IOR determine the lens's optical power. The optical
        # axis is PERPENDICULAR to the drag; the aperture lies ALONG the drag.
        #
        #   Convex (f >= 0): the two surfaces meet at the rim (x=0, y=±a) and
        #     bulge outward along the axis -- thick in the middle. Front surface
        #     sags to (-tt,0), back to (+tt,0).
        #   Concave (f < 0): the surfaces curve inward -- thin in the middle,
        #     with an edge thickness. Front surface sags to (-ct/2,0) (centre
        #     thickness ct), back to (+ct/2,0); edges at x=±rimX.
        #
        # The lens is oriented so its APERTURE lies along the drag
        # (x0,y0)->(x1,y1) and its optical axis is PERPENDICULAR to the
        # aperture. The geometry is built in a local frame (x along the
        # optical axis, y along the aperture) and the whole body is rotated so
        # the aperture aligns with the drag. The rotation angle is
        # atan2(-dx, dy): local-x (optical axis) maps to (dy, -dx)/L, i.e.
        # perpendicular to the drag, and local-y (aperture) maps to the drag
        # direction. This matches the ray tracer's local-frame transform, so
        # the visible shape and the light interaction always agree. (For a
        # symmetric biconvex/biconcave lens the +90/-90 choice is equivalent.)
        ctx = @ctx
        return unless ctx
        dx = lens.x1 - lens.x0
        dy = lens.y1 - lens.y0
        L = Math.sqrt(dx*dx + dy*dy)
        return if L <= 0
        cx = (lens.x0 + lens.x1) * 0.5
        cy = (lens.y0 + lens.y1) * 0.5
        angle = Math.atan2(-dx, dy)
        r = lens.r
        return if r <= 0

        f = lens.f or 0

        # Aperture half-width: the lens is ~L wide (along the drag, i.e.
        # along the aperture), with r as a minimum fallback. Sag tt
        # (half-thickness along the optical axis) grows with |f|, capped at
        # the aperture a (a hemisphere). When tt is below the flat threshold
        # the lens is drawn as a flat slab (two parallel planes, zero optical
        # power) -- matching the ray tracer, which treats these as planes
        # rather than near-zero-radius arcs (the circle math is unreliable as
        # tt -> 0). f=0 is exactly flat.
        a = Math.max(L * 0.5, r)
        tt = a * Math.min(1.0, Math.abs(f) / 2500.0)
        if tt > a
            tt = a
        flatThreshold = 0.5
        isFlat = tt < flatThreshold

        ctx.save()
        ctx.translate(cx, cy)
        ctx.rotate(angle)
        if opts.stroke
            ctx.strokeStyle = '#fc8'
            ctx.lineWidth = 1.5
            ctx.setLineDash([])
        else
            # No fill: the lens body is clear glass. Drawn only as a faint
            # outline so the user can see where it is. The dark edge from a
            # semi-transparent fill is avoided entirely.
            ctx.strokeStyle = 'rgba(255, 255, 255, 0.12)'
            ctx.lineWidth = 1.0
        ctx.beginPath()
        if isFlat
            # Flat slab: a thin rectangle centred on the optical axis, spanning
            # the aperture |y| <= a and half-thickness h along the axis.
            h = flatThreshold
            ctx.rect(-h, -a, 2.0*h, 2.0*a)
        else if f >= 0
            @_drawConvexLens ctx, a, tt
        else
            @_drawConcaveLens ctx, a, tt
        ctx.stroke()
        ctx.restore()

    # Given a circle (cx,cy,R) and three points on it (start, end, mid),
    # return [startAngle, endAngle, anticlockwise] so that ctx.arc draws the
    # arc from start to end passing through mid. Picks the sweep direction by
    # which way around the circle reaches mid first, avoiding angle-wrap bugs.
    _arcParams: (cx, cy, R, pStart, pEnd, pMid) ->
        s = Math.atan2(pStart[1] - cy, pStart[0] - cx)
        e = Math.atan2(pEnd[1] - cy, pEnd[0] - cx)
        m = Math.atan2(pMid[1] - cy, pMid[0] - cx)
        n2 = 2 * Math.PI
        s = ((s % n2) + n2) % n2
        e = ((e % n2) + n2) % n2
        m = ((m % n2) + n2) % n2
        # Clockwise distances from start; if mid is reached before end going
        # clockwise, use clockwise (anticlockwise=false), else anticlockwise.
        dMid = (m - s + n2) % n2
        dEnd = (e - s + n2) % n2
        ac = dMid > dEnd
        return [s, e, ac]

    _drawConvexLens: (ctx, a, tt) ->
        # Biconvex in local frame: rims at (0,±a); the front surface sags to
        # (-tt,0), the back to (+tt,0). Circle through (0,±a) and (±tt,0):
        # centre (±c0,0), R = (a^2+tt^2)/(2tt), c0 = (a^2-tt^2)/(2tt).
        # Front surface is the LEFT arc (circle centre +c0), back the RIGHT
        # arc (circle centre -c0). Draw front arc top->bottom, then back arc
        # bottom->top, close.
        R = (a*a + tt*tt) / (2.0 * tt)
        c0 = (a*a - tt*tt) / (2.0 * tt)
        # Front arc: centre (c0,0), through (0,a),(-tt,0),(0,-a).
        p = @_arcParams(c0, 0, R, [0,a], [0,-a], [-tt,0])
        ctx.arc(c0, 0, R, p[0], p[1], p[2])
        # Back arc: centre (-c0,0), through (0,-a),(tt,0),(0,a).
        p = @_arcParams(-c0, 0, R, [0,-a], [0,a], [tt,0])
        ctx.arc(-c0, 0, R, p[0], p[1], p[2])
        ctx.closePath()


    _drawConcaveLens: (ctx, a, tt) ->
        # Biconcave in local frame: thin in the middle, thick at the edges.
        # Centre thickness ct, edge thickness et = 2*tt + ct, rim at x=±rimX.
        # Front surface passes through rim (-rimX,±a) and centre (-ct/2,0);
        # its circle centre is in the air (cxF < 0). Back is the mirror.
        ct = Math.max(1.0, a * 0.05)
        et = 2.0 * tt + ct
        rimX = et / 2.0
        # Front surface circle through (-rimX,a), (-rimX,-a), (-ct/2,0).
        cxF = (a*a + (et*et - ct*ct) / 4.0) / (ct - et)
        R = Math.abs(cxF + ct / 2.0)
        # Front arc: centre (cxF,0), through (-rimX,a),(-ct/2,0),(-rimX,-a).
        p = @_arcParams(cxF, 0, R, [-rimX,a], [-rimX,-a], [-ct/2,0])
        ctx.arc(cxF, 0, R, p[0], p[1], p[2])
        # Edge thickness: front-bottom rim -> back-bottom rim.
        ctx.lineTo(rimX, -a)
        # Back arc: centre (-cxF,0), through (rimX,-a),(ct/2,0),(rimX,a).
        p = @_arcParams(-cxF, 0, R, [rimX,-a], [rimX,a], [ct/2,0])
        ctx.arc(-cxF, 0, R, p[0], p[1], p[2])
        # Edge thickness: back-top rim -> front-top rim.
        ctx.lineTo(-rimX, a)
        ctx.closePath()

    elapsedSeconds: ->
        t = new Date()
        return (t.getTime() - @startTime.getTime()) * 1e-3

    raysPerSecond: ->
        return @raysTraced / @elapsedSeconds()

    updateSpeedEstimate: ->
        t = @elapsedSeconds()

        # Too soon to get a reliable measurement?
        return if t < 1.0

        # Low pass filter
        speed = @raysTraced / t
        @speedEstimate += (speed - @speedEstimate) * 0.1

    getState: ->
        # Return a deep copy of the scene so undo snapshots are independent of
        # later mutations. A shallow slice() would leave the Segment/lens
        # objects shared with the live scene, so editing a lens (curvature,
        # IOR, materials) after a checkpoint would mutate the snapshot too and
        # undo could never restore the original values.
        return [
            @exposure,
            (@cloneSegment(s) for s in @segments),
            (@cloneLens(l) for l in @lenses),
            @lightX,
            @lightY,
            @lightColor,
            @lightIntensity,
            @bandCount,
            @accurateDispersion,
            @quality,
        ]

    cloneSegment: (s) ->
        # Preserve the Segment class (it has the length() method used by
        # trimSegments), but copy every field so it is independent.
        return new Segment(s.x0, s.y0, s.x1, s.y1, s.diffuse, s.reflective, s.transmissive, s.ior, s.color or [1.0, 1.0, 1.0], s.name)

    cloneLens: (lens) ->
        return {
            x0: lens.x0
            y0: lens.y0
            x1: lens.x1
            y1: lens.y1
            r: lens.r
            f: lens.f
            ior: lens.ior
            diffuse: lens.diffuse
            reflective: lens.reflective
            transmissive: lens.transmissive
            name: lens.name
        }

    setState: (record) ->
        [
            @exposure,
            @segments,
            @lenses,
            @lightX,
            @lightY,
            @lightColor,
            @lightIntensity,
            @bandCount,
            @accurateDispersion,
            @quality,
        ] = record
        # Backward-compat: older snapshots (5-8 elements) have no color/band-count
        # fields; default to white light with dispersion off (bandCount=1).
        @lightColor = [1.0, 1.0, 1.0] unless @lightColor
        @lightIntensity = 1.0 unless @lightIntensity
        @bandCount = 1 unless @bandCount
        @accurateDispersion = true unless @accurateDispersion
        @quality = 2 unless @quality
        @clear()

    getStateBlob: ->
        bytes = []
        # v8 adds per-segment color (3 bytes RGB) to each segment block.
        # v7 adds the light intensity (1 byte) after the v6 fields.
        # v6 adds the render quality level (1 byte) after the v5 fields.
        # v5 adds the accurate-dispersion toggle (1 byte) after the v4 fields.
        # v4 adds the light color (3 bytes RGB) and the dispersion band count
        # (1 byte) AFTER the lenses, so v0-v3 decoders (which stop after the
        # lens block) still parse v4-v8 blobs cleanly. v3 adds per-lens material
        # fields; v2 (per-segment IOR), v1 (lenses, no segment IOR) and v0
        # (segments only) are still decodable below.
        formatVersion = 8

        push8 = (v) ->
            bytes.push(String.fromCharCode(v|0))

        push8F = (v) ->
            # Normalize a float from [0,1] to an 8-bit value
            push8(Math.max(0, Math.min(255, (v * 255)|0)))

        push16 = (v) ->
            push8(((v|0) >> 8) & 0xFF)
            push8((v|0) & 0xFF)

        push8(formatVersion)
        push16(@width)
        push16(@height)
        push16(@lightX)
        push16(@lightY)
        push8F(@exposure)
        push16(@segments.length)

        for s in @segments
            push16(s.x0)
            push16(s.y0)
            push16(s.x1)
            push16(s.y1)
            push8F(s.diffuse)
            push8F(s.reflective)
            push8F(s.transmissive)
            push8F(s.ior - 1.0)
            # v8: segment color tint (R, G, B as 8-bit [0,1]). White = no tint.
            segColor = s.color or [1.0, 1.0, 1.0]
            push8F(segColor[0] or 1.0)
            push8F(segColor[1] or 1.0)
            push8F(segColor[2] or 1.0)

        # Lenses: drag endpoints (x0,y0,x1,y1), radius (half-thickness,
        # unsigned), signed curvature f (sag, not focal length; larger |f|
        # -> more sag -> stronger power), ior (encoded as ior-1 so it fits
        # the 8-bit [0,1] float), and the lens's own material
        # (diffuse/reflective/transmissive). 16 bytes per lens.
        push16(@lenses.length)
        for lens in @lenses
            push16(lens.x0)
            push16(lens.y0)
            push16(lens.x1)
            push16(lens.y1)
            push16(lens.r)
            push16(lens.f)
            push8F(lens.ior - 1.0)
            push8F(lens.diffuse or 0.0)
            push8F(lens.reflective or 0.0)
            push8F(lens.transmissive or 1.0)

        # v4 trailing fields: light color (R, G, B as 8-bit [0,1]) and the
        # dispersion band count (1-10, stored as a single byte).
        push8F(@lightColor[0])
        push8F(@lightColor[1])
        push8F(@lightColor[2])
        push8(@bandCount ? 1 : 1)
        # v5 trailing field: accurate-dispersion toggle (0 = off, 1 = on).
        push8(@accurateDispersion ? 1 : 0)
        # v6 trailing field: render quality (1 = low, 2 = medium, 3 = high).
        push8(@quality ? 2)
        # v7 trailing field: light intensity (0 to 3.0, stored as 8-bit scaled:
        # intensity * 255 / 3.0 so 0 -> 0, 1.0 -> 85, 3.0 -> 255).
        push8(Math.max(0, Math.min(255, Math.round((@lightIntensity or 1.0) * 255 / 3.0))))

        return bytes.join('')

    setStateBlob: (s) ->
        # Validate input before decoding: a malformed or truncated blob (from a
        # bad shared-link hash) must not throw during startup. Only a non-empty
        # string whose first byte is a known format version is decoded; anything
        # else is rejected silently, leaving the scene empty.
        return unless typeof s == 'string'
        return if s.length == 0
        formatVersion = s.charCodeAt(0)
        return unless formatVersion == 0 or formatVersion == 1 or formatVersion == 2 or formatVersion == 3 or formatVersion == 4 or formatVersion == 5 or formatVersion == 6 or formatVersion == 7 or formatVersion == 8
        if formatVersion == 0
            @setStateBlobV0(s)
        else if formatVersion == 1
            @setStateBlobV1(s)
        else if formatVersion == 2
            @setStateBlobV2(s)
        else if formatVersion == 3
            @setStateBlobV3(s)
            # v0-v3 blobs have no light color / band-count fields. Default to
            # white light with bandCount=1 (no dispersion, faithful to the
            # original grayscale, undispersed rendering).
            @lightColor = [1.0, 1.0, 1.0]
            @bandCount = 1
            @accurateDispersion = true
        else
            @setStateBlobV4(s, formatVersion)
            # v4-v8 blobs: setStateBlobV4 decodes the trailing light color and
            # band count. For v5+, it also reads the accurate-dispersion byte.
            # For v4 (no accurate-dispersion byte), default to true.
            if formatVersion >= 5
                @accurateDispersion = s.charCodeAt(@v4TrailingOffset + 4) != 0
            else
                @accurateDispersion = true
            # v6 adds a render quality byte after the accurate-dispersion byte.
            # For v4/v5 (no quality byte), default to medium (2).
            if formatVersion >= 6
                @quality = s.charCodeAt(@v4TrailingOffset + 5)
                @quality = 2 if @quality < 1 or @quality > 3
            else
                @quality = 2
            # v7 adds a light intensity byte after the quality byte.
            # For v4-v6 (no intensity byte), default to 1.0.
            if formatVersion >= 7
                @lightIntensity = s.charCodeAt(@v4TrailingOffset + 6) * 3.0 / 255.0
            else
                @lightIntensity = 1.0
        @clear()

    decode16: (s, n) ->
        # Decode a 16-bit signed big endian number from string 's' starting at location 'n'
        v = (s.charCodeAt(n) << 8) | s.charCodeAt(n + 1)
        if v & 0x8000
            v -= 0x10000
        return v

    decode8F: (s, n) ->
        # Decode an 8-bit value as a float in the range [0, 1]
        return s.charCodeAt(n) / 255.0

    setStateBlobV0: (s) ->
        @width = @decode16 s, 1
        @height = @decode16 s, 3
        @lightX = @decode16 s, 5
        @lightY = @decode16 s, 7
        @exposure = @decode8F s, 9
        numSegments = @decode16 s, 10

        o = 12
        @segments = []
        while numSegments > 0
            numSegments--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            diffuse = @decode8F s, o+8
            reflective = @decode8F s, o+9
            transmissive = @decode8F s, o+10

            o += 11
            @segments.push(new Segment(
                x0, y0, x1, y1, diffuse, reflective, transmissive))

    setStateBlobV1: (s) ->
        # v1 adds lenses after the segments (same segment layout as v0).
        @width = @decode16 s, 1
        @height = @decode16 s, 3
        @lightX = @decode16 s, 5
        @lightY = @decode16 s, 7
        @exposure = @decode8F s, 9
        numSegments = @decode16 s, 10

        o = 12
        @segments = []
        while numSegments > 0
            numSegments--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            diffuse = @decode8F s, o+8
            reflective = @decode8F s, o+9
            transmissive = @decode8F s, o+10

            o += 11
            @segments.push(new Segment(
                x0, y0, x1, y1, diffuse, reflective, transmissive))

        numLenses = @decode16 s, o
        o += 2
        @lenses = []
        while numLenses > 0
            numLenses--

            cx = @decode16 s, o+0
            cy = @decode16 s, o+2
            r = @decode16 s, o+4
            f = @decode16 s, o+6
            ior = 1.0 + @decode8F s, o+8

            o += 10
            # v1/v2 lenses have no material fields; default to fully
            # transmissive (plain refracting glass). Old lenses are stored as
            # a centre + radius; synthesize a horizontal drag-axis body of
            # length 2r so the new endpoint-based model (and the tracer) works.
            @lenses.push({
                x0: cx - r
                y0: cy
                x1: cx + r
                y1: cy
                r: r
                f: f
                ior: ior
                diffuse: 0.0
                reflective: 0.0
                transmissive: 1.0
            })

    setStateBlobV2: (s) ->
        # v2 is v1 plus a per-segment IOR field (12 bytes per segment).
        @width = @decode16 s, 1
        @height = @decode16 s, 3
        @lightX = @decode16 s, 5
        @lightY = @decode16 s, 7
        @exposure = @decode8F s, 9
        numSegments = @decode16 s, 10

        o = 12
        @segments = []
        while numSegments > 0
            numSegments--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            diffuse = @decode8F s, o+8
            reflective = @decode8F s, o+9
            transmissive = @decode8F s, o+10
            ior = 1.0 + @decode8F s, o+11

            o += 12
            @segments.push(new Segment(
                x0, y0, x1, y1, diffuse, reflective, transmissive, ior))

        numLenses = @decode16 s, o
        o += 2
        @lenses = []
        while numLenses > 0
            numLenses--

            cx = @decode16 s, o+0
            cy = @decode16 s, o+2
            r = @decode16 s, o+4
            f = @decode16 s, o+6
            ior = 1.0 + @decode8F s, o+8

            o += 10
            # v2 lenses have no material fields; default to fully transmissive.
            # Old centre+radius lenses are synthesized into a horizontal
            # drag-axis body of length 2r for the endpoint-based model.
            @lenses.push({
                x0: cx - r
                y0: cy
                x1: cx + r
                y1: cy
                r: r
                f: f
                ior: ior
                diffuse: 0.0
                reflective: 0.0
                transmissive: 1.0
            })

    setStateBlobV3: (s) ->
        # v3 stores lenses as drag endpoints + radius + signed curvature f
        # (sag, not focal length) + ior + material (16 bytes per lens);
        # segments use the v2 12-byte layout.
        @width = @decode16 s, 1
        @height = @decode16 s, 3
        @lightX = @decode16 s, 5
        @lightY = @decode16 s, 7
        @exposure = @decode8F s, 9
        numSegments = @decode16 s, 10

        o = 12
        @segments = []
        while numSegments > 0
            numSegments--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            diffuse = @decode8F s, o+8
            reflective = @decode8F s, o+9
            transmissive = @decode8F s, o+10
            ior = 1.0 + @decode8F s, o+11

            o += 12
            @segments.push(new Segment(
                x0, y0, x1, y1, diffuse, reflective, transmissive, ior))

        numLenses = @decode16 s, o
        o += 2
        @lenses = []
        while numLenses > 0
            numLenses--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            r = @decode16 s, o+8
            f = @decode16 s, o+10
            ior = 1.0 + @decode8F s, o+12
            ld = @decode8F s, o+13
            lr = @decode8F s, o+14
            lt = @decode8F s, o+15

            o += 16
            @lenses.push({
                x0: x0
                y0: y0
                x1: x1
                y1: y1
                r: r
                f: f
                ior: ior
                diffuse: ld
                reflective: lr
                transmissive: lt
            })

    setStateBlobV4: (s, fmtVersion) ->
        # v4 is v3 plus the trailing light color (3 bytes RGB) and dispersion
        # band count (1 byte), read after the lens block. v5 adds one more
        # trailing byte for the accurate-dispersion toggle. v8 adds per-segment
        # color (3 bytes RGB) to each segment block (15 bytes instead of 12).
        @width = @decode16 s, 1
        @height = @decode16 s, 3
        @lightX = @decode16 s, 5
        @lightY = @decode16 s, 7
        @exposure = @decode8F s, 9
        numSegments = @decode16 s, 10

        o = 12
        @segments = []
        segStride = if fmtVersion and fmtVersion >= 8 then 15 else 12
        while numSegments > 0
            numSegments--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            diffuse = @decode8F s, o+8
            reflective = @decode8F s, o+9
            transmissive = @decode8F s, o+10
            ior = 1.0 + @decode8F s, o+11
            color = [1.0, 1.0, 1.0]
            if segStride == 15
                color = [
                    @decode8F s, o+12
                    @decode8F s, o+13
                    @decode8F s, o+14
                ]

            o += segStride
            @segments.push(new Segment(
                x0, y0, x1, y1, diffuse, reflective, transmissive, ior, color))

        numLenses = @decode16 s, o
        o += 2
        @lenses = []
        while numLenses > 0
            numLenses--

            x0 = @decode16 s, o+0
            y0 = @decode16 s, o+2
            x1 = @decode16 s, o+4
            y1 = @decode16 s, o+6
            r = @decode16 s, o+8
            f = @decode16 s, o+10
            ior = 1.0 + @decode8F s, o+12
            ld = @decode8F s, o+13
            lr = @decode8F s, o+14
            lt = @decode8F s, o+15

            o += 16
            @lenses.push({
                x0: x0
                y0: y0
                x1: x1
                y1: y1
                r: r
                f: f
                ior: ior
                diffuse: ld
                reflective: lr
                transmissive: lt
            })

        # Trailing v4 fields: light color RGB + dispersion band count (1-10).
        @lightColor = [
            @decode8F s, o+0
            @decode8F s, o+1
            @decode8F s, o+2
        ]
        bc = s.charCodeAt(o + 3)
        @bandCount = if bc >= 1 and bc <= 10 then bc else 1
        # Remember the trailing offset so setStateBlob can read the v5
        # accurate-dispersion byte (at o+4) for v5 blobs.
        @v4TrailingOffset = o

