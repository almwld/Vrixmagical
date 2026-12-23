package com.flutterreality.flutter_reality

import android.app.Activity
import android.content.Context
import java.io.File
import android.graphics.Bitmap
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.media.Image
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.LayoutInflater
import android.view.MotionEvent
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.lifecycle.Lifecycle
import com.google.ar.core.Anchor.CloudAnchorState
import com.google.ar.core.Config
import com.google.ar.core.Frame
import com.google.ar.core.Plane
import com.google.ar.core.Pose
import com.google.ar.core.TrackingState
import com.flutterreality.flutter_reality.Serialization.deserializeArCorePose
import com.flutterreality.flutter_reality.Serialization.serializePose
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.platform.PlatformView
import io.github.sceneview.ar.ARSceneView
import io.github.sceneview.ar.arcore.canHostCloudAnchor
import io.github.sceneview.ar.arcore.fps
import io.github.sceneview.ar.node.AnchorNode
import io.github.sceneview.ar.node.CloudAnchorNode
import io.github.sceneview.gesture.MoveGestureDetector
import io.github.sceneview.gesture.RotateGestureDetector
import io.github.sceneview.math.Position
import io.github.sceneview.geometries.Geometry
import io.github.sceneview.node.GeometryNode
import com.google.android.filament.RenderableManager
import io.github.sceneview.math.Transform
import io.github.sceneview.model.ModelInstance
import io.github.sceneview.node.ModelNode
import io.github.sceneview.node.Node
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import io.github.sceneview.math.Position as ScenePosition
import io.github.sceneview.math.Rotation as SceneRotation
import io.github.sceneview.math.Scale as SceneScale
import io.github.sceneview.texture.ImageTexture
import io.github.sceneview.material.setTexture
import io.github.sceneview.ar.scene.PlaneRenderer
import io.flutter.FlutterInjector
import io.github.sceneview.node.CylinderNode
import io.github.sceneview.math.Direction
import io.github.sceneview.math.Rotation
import io.github.sceneview.math.Scale
import io.github.sceneview.math.colorOf
import io.github.sceneview.loaders.MaterialLoader
import com.google.ar.core.exceptions.SessionPausedException
import com.google.ar.core.exceptions.NotYetAvailableException

class ArView(
    context: Context,
    private val activity: Activity,
    private val lifecycle: Lifecycle,
    private val messenger: BinaryMessenger,
    id: Int,
) : PlatformView, ARObjectHostApi, ARAnchorHostApi {
    private val TAG: String = ArView::class.java.name
    private val viewId: Int = id
    private val channelSuffix: String = id.toString()
    private val viewContext: Context = context
    private var sceneView: ARSceneView
    private val mainScope = CoroutineScope(Dispatchers.Main)
    private val scanChannel = MethodChannel(messenger, "flutter_reality/scan_$channelSuffix")
    private val meshChannel = MethodChannel(messenger, "flutter_reality/mesh_$channelSuffix")
    @Volatile private var pendingScanResult: MethodChannel.Result? = null
    @Volatile private var depthSupportStatus = "notChecked"
    @Volatile private var lastCameraTrackingState = "notAvailable"
    @Volatile private var renderedFrameCount = 0L
    private var lastRawDepthTimestamp: Long? = null
    private var worldOriginNode: Node? = null

    private val rootLayout: ViewGroup = FrameLayout(context)

    private val sessionFlutterApi = ARSessionFlutterApi(messenger, channelSuffix)
    private val objectFlutterApi = ARObjectFlutterApi(messenger, channelSuffix)
    private val anchorFlutterApi = ARAnchorFlutterApi(messenger, channelSuffix)
    private val nodesMap = mutableMapOf<String, ModelNode>()
    private val deformableNodes = mutableMapOf<String, GeometryNode>()
    private val deformableIndices = mutableMapOf<String, List<Int>>()
    private var selectedNode: Node? = null
    private val detectedPlanes = mutableSetOf<Plane>()
    private val anchorNodesMap = mutableMapOf<String, AnchorNode>()
    private var showAnimatedGuide = true
    private var showFeaturePoints = false
    private val pointCloudNodes = mutableListOf<PointCloudNode>()
    private var lastPointCloudTimestamp: Long? = null
    private var lastPointCloudFrame: Frame? = null
    private var pointCloudModelInstances = mutableListOf<ModelInstance>()
    private var handlePans = false
    private var handleRotation = false
    private var isSessionPaused = false

    private class PointCloudNode(
        modelInstance: ModelInstance,
        var id: Int,
        var confidence: Float,
    ) : ModelNode(modelInstance)

    init {
        Log.i(TAG, "init: viewId=$viewId lifecycleState=${lifecycle.currentState}")
        sceneView = ARSceneView(
            context = viewContext,
            sharedLifecycle = lifecycle,
            sessionConfiguration = { session, config ->
                // Use registered ARCore depth when the device advertises support.
                // Hand-to-world interaction depends on metric depth; disabling depth
                // unconditionally left MediaPipe with screen landmarks only and made
                // pinch-to-object manipulation impossible.
                val automaticSupported = runCatching {
                    session.isDepthModeSupported(Config.DepthMode.AUTOMATIC)
                }.getOrDefault(false)
                val rawSupported = runCatching {
                    session.isDepthModeSupported(Config.DepthMode.RAW_DEPTH_ONLY)
                }.getOrDefault(false)
                val selectedDepthMode = when {
                    automaticSupported -> Config.DepthMode.AUTOMATIC
                    rawSupported -> Config.DepthMode.RAW_DEPTH_ONLY
                    else -> Config.DepthMode.DISABLED
                }
                depthSupportStatus = when (selectedDepthMode) {
                    Config.DepthMode.AUTOMATIC -> "automaticEnabled"
                    Config.DepthMode.RAW_DEPTH_ONLY -> "rawEnabled"
                    else -> "unsupported"
                }
                config.apply {
                    depthMode = selectedDepthMode
                    instantPlacementMode = Config.InstantPlacementMode.DISABLED
                    lightEstimationMode = Config.LightEstimationMode.ENVIRONMENTAL_HDR
                    focusMode = Config.FocusMode.AUTO
                    planeFindingMode = Config.PlaneFindingMode.HORIZONTAL_AND_VERTICAL
                }
                Log.i(TAG, "ARCore preview configured: depth=$selectedDepthMode ($depthSupportStatus)")
            },
            onSessionFailed = { exception ->
                val detail = exception.message?.takeIf { it.isNotBlank() }
                    ?: exception.cause?.message?.takeIf { it.isNotBlank() }
                    ?: exception.javaClass.simpleName
                Log.e(TAG, "ARCore session failed: $detail", exception)
                mainScope.launch {
                    sessionFlutterApi.onError("AR session failed (${exception.javaClass.simpleName}): $detail")
                }
            },
        )

        rootLayout.addView(sceneView)

        scanChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "captureSynchronizedFrame" -> {
                    if (pendingScanResult != null) result.error("CAPTURE_BUSY", "Capture already pending", null)
                    else if (isSessionPaused) result.error("SESSION_PAUSED", "Resume AR first", null)
                    else {
                        pendingScanResult = result
                        Handler(Looper.getMainLooper()).postDelayed({
                            if (pendingScanResult === result) {
                                pendingScanResult = null
                                result.error(
                                    "FRAME_TIMEOUT",
                                    "No trackable ARCore frame arrived within 5 seconds " +
                                        "(tracking=$lastCameraTrackingState, depth=$depthSupportStatus, frames=$renderedFrameCount)",
                                    null,
                                )
                            }
                        }, 5000)
                    }
                }
                else -> result.notImplemented()
            }
        }
        meshChannel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "add" -> result.success(addDeformableMesh(call))
                    "update" -> {
                        updateDeformableMesh(call)
                        result.success(null)
                    }
                    "remove" -> {
                        removeDeformableMesh(call)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("DEFORMABLE_MESH_ERROR", error.message, null)
            }
        }
        ARSessionHostApi.setUp(messenger, SessionApiHandler(), channelSuffix)
        ARObjectHostApi.setUp(messenger, this, channelSuffix)
        ARAnchorHostApi.setUp(messenger, this, channelSuffix)
    }

    private fun meshArguments(call: MethodCall): Map<*, *> =
        call.arguments as? Map<*, *>
            ?: throw IllegalArgumentException("Mesh arguments must be a map.")

    private fun readNumberList(value: Any?, label: String): List<Double> =
        (value as? List<*>)?.map { item ->
            (item as? Number)?.toDouble()
                ?: throw IllegalArgumentException("$label must contain only numbers.")
        } ?: throw IllegalArgumentException("$label is missing.")

    private fun readIndexList(value: Any?): List<Int> =
        (value as? List<*>)?.map { item ->
            val number = item as? Number
                ?: throw IllegalArgumentException("Mesh indices must contain integers.")
            val index = number.toInt()
            if (number.toDouble() != index.toDouble()) {
                throw IllegalArgumentException("Mesh indices must contain integers.")
            }
            index
        } ?: throw IllegalArgumentException("Mesh indices are missing.")

    private fun validateMeshBuffers(
        positions: List<Double>,
        indices: List<Int>,
        transform: List<Double>,
    ) {
        if (positions.size < 12 || positions.size % 3 != 0 ||
            positions.size / 3 > 25000 ||
            indices.isEmpty() || indices.size % 3 != 0 ||
            indices.size > 150000 ||
            positions.any { !it.isFinite() } ||
            indices.any { it < 0 || it >= positions.size / 3 } ||
            transform.size != 16 || transform.any { !it.isFinite() }) {
            throw IllegalArgumentException("Mesh buffers or transform are invalid or exceed mobile limits.")
        }
        val sx = kotlin.math.sqrt(
            transform[0] * transform[0] +
                transform[1] * transform[1] +
                transform[2] * transform[2],
        )
        val sy = kotlin.math.sqrt(
            transform[4] * transform[4] +
                transform[5] * transform[5] +
                transform[6] * transform[6],
        )
        val sz = kotlin.math.sqrt(
            transform[8] * transform[8] +
                transform[9] * transform[9] +
                transform[10] * transform[10],
        )
        if (sx <= 1e-6 || sy <= 1e-6 || sz <= 1e-6) {
            throw IllegalArgumentException("Mesh transform must be invertible.")
        }
    }

    private fun buildDeformableVertices(
        positions: List<Double>,
        indices: List<Int>,
    ): List<Geometry.Vertex> {
        val count = positions.size / 3
        val normals = Array(count) { FloatArray(3) }
        for (i in indices.indices step 3) {
            val a = indices[i]
            val b = indices[i + 1]
            val c = indices[i + 2]
            val abx = positions[b * 3] - positions[a * 3]
            val aby = positions[b * 3 + 1] - positions[a * 3 + 1]
            val abz = positions[b * 3 + 2] - positions[a * 3 + 2]
            val acx = positions[c * 3] - positions[a * 3]
            val acy = positions[c * 3 + 1] - positions[a * 3 + 1]
            val acz = positions[c * 3 + 2] - positions[a * 3 + 2]
            val nx = (aby * acz - abz * acy).toFloat()
            val ny = (abz * acx - abx * acz).toFloat()
            val nz = (abx * acy - aby * acx).toFloat()
            for (vertex in intArrayOf(a, b, c)) {
                normals[vertex][0] += nx
                normals[vertex][1] += ny
                normals[vertex][2] += nz
            }
        }
        return List(count) { index ->
            val normal = normals[index]
            val length = kotlin.math.sqrt(
                normal[0] * normal[0] +
                    normal[1] * normal[1] +
                    normal[2] * normal[2],
            )
            val inverseLength = if (length > 1e-8f) 1f / length else 1f
            Geometry.Vertex(
                position = Position(
                    positions[index * 3].toFloat(),
                    positions[index * 3 + 1].toFloat(),
                    positions[index * 3 + 2].toFloat(),
                ),
                normal = Direction(
                    normal[0] * inverseLength,
                    normal[1] * inverseLength,
                    normal[2] * inverseLength,
                ),
            )
        }
    }

    private fun applyDeformableTransform(node: GeometryNode, values: List<Double>) {
        node.position = Position(
            values[12].toFloat(),
            values[13].toFloat(),
            values[14].toFloat(),
        )
        node.rotation = Rotation(
            x = kotlin.math.atan2(values[6].toFloat(), values[10].toFloat()),
            y = kotlin.math.atan2(
                -values[2].toFloat(),
                kotlin.math.sqrt(
                    values[6].toFloat() * values[6].toFloat() +
                        values[10].toFloat() * values[10].toFloat(),
                ),
            ),
            z = kotlin.math.atan2(values[1].toFloat(), values[0].toFloat()),
        )
        node.scale = Scale(
            x = kotlin.math.sqrt(
                (values[0] * values[0] + values[1] * values[1] + values[2] * values[2]).toFloat(),
            ),
            y = kotlin.math.sqrt(
                (values[4] * values[4] + values[5] * values[5] + values[6] * values[6]).toFloat(),
            ),
            z = kotlin.math.sqrt(
                (values[8] * values[8] + values[9] * values[9] + values[10] * values[10]).toFloat(),
            ),
        )
    }

    private fun addDeformableMesh(call: MethodCall): Boolean {
        val args = meshArguments(call)
        val id = args["id"] as? String
            ?: throw IllegalArgumentException("Mesh id is missing.")
        if (id.isBlank() || deformableNodes.containsKey(id)) {
            throw IllegalArgumentException("Mesh id is empty or already exists.")
        }
        val positions = readNumberList(args["positions"], "positions")
        val indices = readIndexList(args["indices"])
        val transform = readNumberList(args["transform"], "transform")
        validateMeshBuffers(positions, indices, transform)
        val vertices = buildDeformableVertices(positions, indices)
        val geometry = Geometry.Builder(RenderableManager.PrimitiveType.TRIANGLES)
            .vertices(vertices)
            .indices(indices)
            .build(sceneView.engine)
        val color = (args["color"] as? Number)?.toInt() ?: 0xFF0A8F83.toInt()
        val metallic = ((args["metallic"] as? Number)?.toFloat() ?: 0.05f).coerceIn(0f, 1f)
        val roughness = ((args["roughness"] as? Number)?.toFloat() ?: 0.72f).coerceIn(0f, 1f)
        val material = sceneView.materialLoader.createColorInstance(color, metallic, roughness)
        val node = GeometryNode(sceneView.engine, geometry, material).apply {
            name = id
        }
        applyDeformableTransform(node, transform)
        sceneView.addChildNode(node)
        deformableNodes[id] = node
        deformableIndices[id] = indices
        return true
    }

    private fun updateDeformableMesh(call: MethodCall) {
        val args = meshArguments(call)
        val id = args["id"] as? String
            ?: throw IllegalArgumentException("Mesh id is missing.")
        val node = deformableNodes[id]
            ?: throw IllegalArgumentException("Deformable mesh $id was not found.")
        val positions = readNumberList(args["positions"], "positions")
        val indices = deformableIndices[id]
            ?: throw IllegalStateException("Deformable mesh topology is missing.")
        val transform = readNumberList(args["transform"], "transform")
        if (positions.size != node.geometry.vertices.size * 3) {
            throw IllegalArgumentException("Deformable mesh vertex count cannot change during an update.")
        }
        validateMeshBuffers(positions, indices, transform)
        node.updateGeometry(buildDeformableVertices(positions, indices), listOf(indices))
        applyDeformableTransform(node, transform)
    }

    private fun removeDeformableMesh(call: MethodCall) {
        val args = meshArguments(call)
        val id = args["id"] as? String
            ?: throw IllegalArgumentException("Mesh id is missing.")
        val node = deformableNodes.remove(id) ?: return
        deformableIndices.remove(id)
        sceneView.removeChildNode(node)
        node.destroy()
    }

    private suspend fun disableCameraImpl() {
        try {
            isSessionPaused = true
            sceneView.session?.pause()
        } catch (e: Exception) {
            throw FlutterError("DISABLE_CAMERA_ERROR", e.message, null)
        }
    }

    private suspend fun enableCameraImpl() {
        try {
            isSessionPaused = false
            sceneView.session?.resume()
        } catch (e: Exception) {
            throw FlutterError("ENABLE_CAMERA_ERROR", e.message, null)
        }
    }

    // Resolves `relativeUri` against `baseDir` and returns null if the result would
    // escape `baseDir` (e.g. via a "../" path-traversal segment). `node.uri` is
    // developer-supplied on the Dart side, but a host app that forwards an
    // externally-controlled string (e.g. from a server-driven model catalog)
    // without validating it could otherwise reach arbitrary files the app's own
    // sandbox can read/write.
    private fun resolveWithinBaseDir(baseDir: File, relativeUri: String): String? {
        val resolved = File(baseDir, relativeUri).canonicalFile
        val canonicalBase = baseDir.canonicalFile
        return if (resolved.path == canonicalBase.path || resolved.path.startsWith(canonicalBase.path + File.separator)) {
            resolved.path
        } else {
            null
        }
    }

    private suspend fun buildModelNode(node: NodeMessage): ModelNode? {
        var fileLocation = node.uri ?: return null
        when (node.type.toInt()) {
            0 -> { // GLTF2 Model from Flutter asset folder
                val loader = FlutterInjector.instance().flutterLoader()
                fileLocation = loader.getLookupKeyForAsset(fileLocation)
            }
            1 -> { // GLB Model from the web
            }
            2 -> { // fileSystemAppFolderGLB
            }
            3 -> { // fileSystemAppFolderGLTF2
                val baseDir = File(viewContext.getApplicationInfo().dataDir, "app_flutter")
                fileLocation = resolveWithinBaseDir(baseDir, fileLocation) ?: return null
            }
            4 -> { // fileSystemAppSupportGLTF2
                fileLocation = resolveWithinBaseDir(viewContext.filesDir, fileLocation) ?: return null
            }
            else -> {
                return null
            }
        }

        val transformation = node.transformation
        if (transformation.isEmpty()) {
            return null
        }

        return try {
            sceneView.modelLoader.loadModelInstance(fileLocation)?.let { modelInstance ->
                object : ModelNode(
                    modelInstance = modelInstance,
                    scaleToUnits = transformation.first().toFloat(),
                ) {
                    override fun onMove(detector: MoveGestureDetector, e: MotionEvent): Boolean {
                        if (handlePans) {
                            val defaultResult = super.onMove(detector, e)
                            name?.let { n -> mainScope.launch { objectFlutterApi.onPanChange(n) } }
                            return defaultResult
                        }
                        return false
                    }

                    override fun onMoveBegin(detector: MoveGestureDetector, e: MotionEvent): Boolean {
                        if (handlePans) {
                            val defaultResult = super.onMoveBegin(detector, e)
                            name?.let { n -> mainScope.launch { objectFlutterApi.onPanStart(n) } }
                            return defaultResult
                        }
                        return false
                    }

                    override fun onMoveEnd(detector: MoveGestureDetector, e: MotionEvent) {
                        if (handlePans) {
                            super.onMoveEnd(detector, e)
                            name?.let { n ->
                                mainScope.launch {
                                    objectFlutterApi.onPanEnd(
                                        NodeTransformEventMessage(
                                            name = n,
                                            transform = transform.toFloatArray().map { it.toDouble() },
                                        ),
                                    )
                                }
                            }
                        }
                    }

                    override fun onRotateBegin(detector: RotateGestureDetector, e: MotionEvent): Boolean {
                        if (handleRotation) {
                            val defaultResult = super.onRotateBegin(detector, e)
                            name?.let { n -> mainScope.launch { objectFlutterApi.onRotationStart(n) } }
                            return defaultResult
                        }
                        return false
                    }

                    override fun onRotate(detector: RotateGestureDetector, e: MotionEvent): Boolean {
                        if (handleRotation) {
                            val defaultResult = super.onRotate(detector, e)
                            name?.let { n -> mainScope.launch { objectFlutterApi.onRotationChange(n) } }
                            return defaultResult
                        }
                        return false
                    }

                    override fun onRotateEnd(detector: RotateGestureDetector, e: MotionEvent) {
                        if (handleRotation) {
                            super.onRotateEnd(detector, e)
                            name?.let { n ->
                                mainScope.launch {
                                    objectFlutterApi.onRotationEnd(
                                        NodeTransformEventMessage(
                                            name = n,
                                            transform = transform.toFloatArray().map { it.toDouble() },
                                        ),
                                    )
                                }
                            }
                        }
                    }
                }.apply {
                    // isRotationEditable is gated behind isEditable in the sceneview library
                    // (isRotationEditable getter == isEditable && field), so without setting
                    // isEditable it always evaluates to false and the library's own gesture
                    // arbitration between rotate/scale never resolves in rotate's favor (see
                    // https://github.com/SceneView/sceneview-android/issues/100).
                    isEditable = handleRotation
                    isRotationEditable = handleRotation
                    // Deliberately NOT setting isPositionEditable here. Pan already works by a
                    // different route: the base Node.onMove(detector, e) delegates to the
                    // parent (AnchorNode) whenever isPositionEditable() is false, and AnchorNode
                    // hardcodes its own isPositionEditable to true in its constructor -
                    // dragging actually moves/recreates the anchor, not this node's local
                    // transform. Setting isEditable above (needed for rotation) would also
                    // unmask isPositionEditable's getter if its field were true, switching pan
                    // to a local-hit-test code path that requires the raycast hit's node to
                    // equal this node's parent - which doesn't hold in practice and silently
                    // breaks dragging. Leaving the field at its default (false) keeps pan on
                    // the anchor-delegation path that already works.
                    // isScaleEditable defaults to true in the base Node class, and setting
                    // isEditable above unmasks it: since this plugin doesn't expose a
                    // handleScale flag (no Dart-side control over it, no tests for it), leave
                    // pinch-to-scale off rather than ship an uncontrolled, untested capability.
                    isScaleEditable = false
                    name = node.name
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
            null
        }
    }

    override suspend fun addNodeToPlaneAnchor(node: NodeMessage, anchor: AnchorMessage): Boolean {
        val anchorNode = anchorNodesMap[anchor.name] ?: return false
        return try {
            val builtNode = buildModelNode(node) ?: return false
            anchorNode.addChildNode(builtNode)
            sceneView.addChildNode(anchorNode)
            builtNode.name?.let { nodesMap[it] = builtNode }
            true
        } catch (e: Exception) {
            false
        }
    }

    private suspend fun initSession(config: SessionConfigMessage) {
        try {
            handlePans = config.handlePans
            handleRotation = config.handleRotation

            sceneView.session?.let { session ->
                session.configure(session.config.apply {
                    // Normal AR preview must not depend on the optional depth pipeline.
                    depthMode = Config.DepthMode.DISABLED
                    planeFindingMode = when (config.planeDetectionConfig.toInt()) {
                        1 -> Config.PlaneFindingMode.HORIZONTAL
                        2 -> Config.PlaneFindingMode.VERTICAL
                        3 -> Config.PlaneFindingMode.HORIZONTAL_AND_VERTICAL
                        else -> Config.PlaneFindingMode.DISABLED
                    }
                })
            }

            handleShowWorldOrigin(config.showWorldOrigin)

            sceneView.apply {
                // VRIX fork uses SceneView's default environment (optional upstream HDR asset omitted).
                planeRenderer.isEnabled = config.showPlanes
                planeRenderer.isVisible = config.showPlanes
                planeRenderer.planeRendererMode = PlaneRenderer.PlaneRendererMode.RENDER_ALL

                if (config.showFeaturePoints) {
                    showFeaturePoints = true
                } else {
                    showFeaturePoints = false
                    pointCloudNodes.toList().forEach { removePointCloudNode(it) }
                }

                onFrame = { frameTime ->
                    try {
                        if (!isSessionPaused) {
                            // ARSceneView's own per-frame callback (the protected onFrame(Long)
                            // that invokes this lambda) already calls session.updateOrNull() once
                            // before we ever get here, and stashes the result in its `frame`
                            // property (confirmed by decompiling arsceneview 2.3.0:
                            // ARSceneView.onFrame() updates ARCore, feeds the camera
                            // stream/camera node/light estimator/plane renderer from that result,
                            // then exposes it via the public `frame` getter). Calling
                            // session.update() again here was a second full ARCore update - image
                            // acquisition plus plane/point-cloud/anchor tracking - every single
                            // rendered frame, for the entire time the AR view was active. Reusing
                            // the already-updated frame avoids that duplicate per-frame cost.
                            frame?.let { frame ->
                                renderedFrameCount += 1
                                lastCameraTrackingState = frame.camera.trackingState.name
                                tryCaptureSynchronizedFrame(frame)
                                if (showAnimatedGuide) {
                                    frame.getUpdatedTrackables(Plane::class.java).forEach { plane ->
                                        if (plane.trackingState == TrackingState.TRACKING) {
                                            rootLayout.findViewWithTag<View>("hand_motion_layout")?.let { handMotionLayout ->
                                                rootLayout.removeView(handMotionLayout)
                                                showAnimatedGuide = false
                                            }
                                        }
                                    }
                                }

                                if (showFeaturePoints) {
                                    val currentFps = frame.fps(lastPointCloudFrame)
                                    if (currentFps < 10) {
                                        frame.acquirePointCloud()?.let { pointCloud ->
                                            if (pointCloud.timestamp != lastPointCloudTimestamp) {
                                                lastPointCloudFrame = frame
                                                lastPointCloudTimestamp = pointCloud.timestamp

                                                val pointsSize = pointCloud.ids?.limit() ?: 0

                                                pointCloudNodes.toList().forEach { removePointCloudNode(it) }

                                                val pointsBuffer = pointCloud.points
                                                for (index in 0 until pointsSize) {
                                                    val pointIndex = index * 4
                                                    val position =
                                                        Position(
                                                            pointsBuffer[pointIndex],
                                                            pointsBuffer[pointIndex + 1],
                                                            pointsBuffer[pointIndex + 2],
                                                        )
                                                    val confidence = pointsBuffer[pointIndex + 3]
                                                    addPointCloudNode(index, position, confidence)
                                                }

                                                pointCloud.release()
                                            }
                                        }
                                    }
                                }

                                frame.getUpdatedTrackables(Plane::class.java).forEach { plane ->
                                    if (plane.trackingState == TrackingState.TRACKING &&
                                        !detectedPlanes.contains(plane)
                                    ) {
                                        detectedPlanes.add(plane)
                                        mainScope.launch {
                                            sessionFlutterApi.onPlaneDetected(detectedPlanes.size.toLong())
                                        }
                                    }
                                }
                            }
                        }
                    } catch (e: Exception) {
                        when (e) {
                            is SessionPausedException -> {
                                Log.d(TAG, "Session paused, skipping frame update")
                            }
                            else -> {
                                Log.e(TAG, "Error during frame update", e)
                                e.printStackTrace()
                            }
                        }
                    }
                }

                setOnGestureListener(
                    onSingleTapConfirmed = { motionEvent: MotionEvent, node: Node? ->
                        if (node != null) {
                            var anchorName: String? = null
                            var currentNode: Node? = node
                            while (currentNode != null) {
                                anchorNodesMap.forEach { (name, anchorNode) ->
                                    if (currentNode == anchorNode) {
                                        anchorName = name
                                        return@forEach
                                    }
                                }
                                if (anchorName != null) break
                                currentNode = currentNode.parent
                            }
                            if (config.handleTaps) {
                                mainScope.launch { objectFlutterApi.onNodeTap(listOf(anchorName)) }
                            }
                            true
                        } else {
                            session?.update()?.let { frame ->
                                val hitResults = frame.hitTest(motionEvent)

                                Log.d("ArView", "Hit Results count: ${hitResults.size}")

                                val planeHits =
                                    hitResults
                                        .filter { hit ->
                                            val trackable = hit.trackable
                                            trackable is Plane && trackable.trackingState == TrackingState.TRACKING
                                        }.map { hit ->
                                            HitTestResultMessage(
                                                type = 1L,
                                                distance = hit.distance.toDouble(),
                                                worldTransform = serializePose(hit.hitPose).toList(),
                                            )
                                        }
                                mainScope.launch {
                                    sessionFlutterApi.onPlaneOrPointTap(planeHits)
                                }
                            }
                            true
                        }
                    },
                )

                if (config.showAnimatedGuide && showAnimatedGuide) {
                    val handMotionLayout =
                        LayoutInflater
                            .from(context)
                            .inflate(R.layout.sceneform_hand_layout, rootLayout, false)
                            .apply {
                                tag = "hand_motion_layout"
                            }
                    rootLayout.addView(handMotionLayout)
                }

                val customPlaneTexturePath = config.customPlaneTexturePath
                if (customPlaneTexturePath != null) {
                    try {
                        val loader = FlutterInjector.instance().flutterLoader()
                        val assetKey = loader.getLookupKeyForAsset(customPlaneTexturePath)
                        val customPlaneTexture =
                            ImageTexture
                                .Builder()
                                .bitmap(materialLoader.assets, assetKey)
                                .build(engine)
                        planeRenderer.planeMaterial.defaultInstance.apply {
                            setTexture(PlaneRenderer.MATERIAL_TEXTURE, customPlaneTexture)
                        }
                    } catch (e: Exception) {
                        Log.e(TAG, "Error applying custom plane texture: ${e.message}")
                        Log.e(TAG, "Stack trace:", e)
                    }
                }
            }
        } catch (e: Exception) {
            throw FlutterError("AR_VIEW_ERROR", e.message, null)
        }
    }

    override suspend fun initialize() {
        // ARObjectHostApi.initialize() has nothing to set up: node bookkeeping is
        // lazily initialized and shared with the session's sceneView.
    }

    override suspend fun addNode(node: NodeMessage): Boolean {
        return try {
            val builtNode = buildModelNode(node) ?: return false
            sceneView.addChildNode(builtNode)
            builtNode.name?.let { nodesMap[it] = builtNode }
            true
        } catch (e: Exception) {
            false
        }
    }

    override suspend fun removeNode(name: String) {
        val node = nodesMap[name]
            ?: throw FlutterError("NODE_NOT_FOUND", "Node with name $name not found", null)
        try {
            node.parent?.removeChildNode(node)
            sceneView.removeChildNode(node)
            node.destroy()
            // ModelLoader.loadModelInstance creates a brand new FilamentAsset on every
            // call (confirmed by decompiling ModelLoader.createModel: it always calls
            // assetLoader.createAsset(buffer), never a cache lookup by path) - so this
            // asset is never shared with another node, and destroying it here is safe.
            // node.destroy() alone only releases the root entity's transform, not the
            // underlying mesh/texture buffers, which otherwise leak on every removal.
            sceneView.modelLoader.destroyModel(node.model)
            nodesMap.remove(name)
        } catch (e: Exception) {
            throw FlutterError("REMOVE_NODE_ERROR", e.message, null)
        }
    }

    override suspend fun transformationChanged(name: String, transformation: List<Double>) {
        if (!handlePans && !handleRotation) return
        try {
            if (transformation.size != 16) {
                throw FlutterError("INVALID_TRANSFORMATION", "Transformation must be a 4x4 matrix (16 values)", null)
            }
            val node = nodesMap[name]
                ?: throw FlutterError("NODE_NOT_FOUND", "Node with name $name not found", null)

            node.apply {
                transform(
                    position = ScenePosition(
                        x = transformation[12].toFloat(),
                        y = transformation[13].toFloat(),
                        z = transformation[14].toFloat(),
                    ),
                    rotation = SceneRotation(
                        x = kotlin.math.atan2(transformation[6].toFloat(), transformation[10].toFloat()),
                        y = kotlin.math.atan2(
                            -transformation[2].toFloat(),
                            kotlin.math.sqrt(
                                transformation[6].toFloat() * transformation[6].toFloat() +
                                    transformation[10].toFloat() * transformation[10].toFloat(),
                            ),
                        ),
                        z = kotlin.math.atan2(transformation[1].toFloat(), transformation[0].toFloat()),
                    ),
                    scale = SceneScale(
                        x = kotlin.math.sqrt(
                            (
                                transformation[0] * transformation[0] + transformation[1] * transformation[1] +
                                    transformation[2] * transformation[2]
                                ).toFloat(),
                        ),
                        y = kotlin.math.sqrt(
                            (
                                transformation[4] * transformation[4] + transformation[5] * transformation[5] +
                                    transformation[6] * transformation[6]
                                ).toFloat(),
                        ),
                        z = kotlin.math.sqrt(
                            (
                                transformation[8] * transformation[8] + transformation[9] * transformation[9] +
                                    transformation[10] * transformation[10]
                                ).toFloat(),
                        ),
                    ),
                )
            }
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("TRANSFORM_NODE_ERROR", e.message, null)
        }
    }

    override suspend fun removeAnchor(name: String) {
        try {
            val anchor = anchorNodesMap[name]
                ?: throw FlutterError("ANCHOR_NOT_FOUND", "Anchor with name $name not found", null)
            sceneView.removeChildNode(anchor)
            anchor.anchor?.detach()
            anchor.destroy()
            anchorNodesMap.remove(name)
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("REMOVE_ANCHOR_ERROR", e.message, null)
        }
    }


    private data class DepthCopy(
        val width: Int, val height: Int, val imageTimestampNs: Long,
        val values: ByteArray, val confidence: ByteArray, val confidenceAvailable: Boolean,
        val isRaw: Boolean, val isReprojected: Boolean, val intrinsics: Map<String, Any>,
    )


    private fun copyYuv(image: Image): ByteArray {
        val w=image.width; val h=image.height
        val yp=image.planes[0]; val up=image.planes[1]; val vp=image.planes[2]
        val yb=yp.buffer.duplicate(); val ub=up.buffer.duplicate(); val vb=vp.buffer.duplicate()
        val out=ByteArray(w*h*3/2); var k=0
        for(y in 0 until h) for(x in 0 until w) out[k++]=yb.get(y*yp.rowStride+x*yp.pixelStride)
        for(y in 0 until h/2) for(x in 0 until w/2) {
            out[k++]=vb.get(y*vp.rowStride+x*vp.pixelStride)
            out[k++]=ub.get(y*up.rowStride+x*up.pixelStride)
        }
        return out
    }

    private fun encodeYuv(data: ByteArray, w: Int, h: Int): ByteArray {
        val out=ByteArrayOutputStream()
        if(!YuvImage(data,ImageFormat.NV21,w,h,null).compressToJpeg(Rect(0,0,w,h),88,out))
            throw IllegalStateException("Camera frame JPEG encoding failed")
        return out.toByteArray()
    }

    private fun intrinsicsMap(
        fx: Float,
        fy: Float,
        cx: Float,
        cy: Float,
        width: Int,
        height: Int,
    ): Map<String, Any> = mapOf(
        "fx" to fx.toDouble(),
        "fy" to fy.toDouble(),
        "cx" to cx.toDouble(),
        "cy" to cy.toDouble(),
        "width" to width,
        "height" to height,
    )

    private fun copyDepth(frame: Frame, image: Image, confidenceImage: Image?, raw: Boolean): DepthCopy {
        val w=image.width; val h=image.height; val p=image.planes[0]; val src=p.buffer.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        val values=ByteBuffer.allocate(w*h*4).order(ByteOrder.LITTLE_ENDIAN)
        for(y in 0 until h) for(x in 0 until w) {
            val mm=src.getShort(y*p.rowStride+x*p.pixelStride).toInt() and 0xffff
            values.putFloat(if(mm==0) 0f else mm/1000f)
        }
        val confidence=ByteArray(w*h); var hasConfidence=false
        if(confidenceImage!=null) {
            val cp=confidenceImage.planes[0]; val cb=cp.buffer.duplicate()
            for(y in 0 until h) for(x in 0 until w) {
                val sx=(x.toLong()*confidenceImage.width/w).toInt()
                val sy=(y.toLong()*confidenceImage.height/h).toInt()
                confidence[y*w+x]=cb.get(sy*cp.rowStride+sx*cp.pixelStride)
            }
            hasConfidence=true
        } else confidence.fill(0xff.toByte())
        // Depth and the CPU RGB image are registered to the same camera image
        // intrinsics. Texture intrinsics can describe a cropped GPU texture and
        // would shift the RGB-D projection on devices with a different crop.
        val intr=frame.camera.imageIntrinsics; val f=intr.focalLength; val c=intr.principalPoint; val d=intr.imageDimensions
        val scaledIntrinsics = scaleDepthIntrinsics(f[0], f[1], c[0], c[1], d[0], d[1], w, h)
        val timestamp=image.timestamp
        val reprojection=raw && lastRawDepthTimestamp==timestamp
        if(raw) lastRawDepthTimestamp=timestamp
        return DepthCopy(w,h,timestamp,values.array(),confidence,hasConfidence,raw,reprojection,
            scaledIntrinsics.toChannelMap())
    }

    private fun tryCaptureSynchronizedFrame(frame: Frame) {
        val result=pendingScanResult ?: return
        if(frame.camera.trackingState!=TrackingState.TRACKING) return
        var rgb: Image?=null; var depth: Image?=null; var confidence: Image?=null
        try {
            val cameraImage = frame.acquireCameraImage()
            rgb = cameraImage
            val rgbWidth = cameraImage.width
            val rgbHeight = cameraImage.height
            val nv21=copyYuv(cameraImage)
            val camera=frame.camera; val intr=camera.imageIntrinsics
            val f=intr.focalLength; val c=intr.principalPoint; val d=intr.imageDimensions
            if (d[0] != rgbWidth || d[1] != rgbHeight) {
                throw IllegalStateException("ARCore CPU image dimensions do not match image intrinsics")
            }
            val rgbIntr=intrinsicsMap(f[0],f[1],c[0],c[1],rgbWidth,rgbHeight)
            var raw=false
            var depthCopy: DepthCopy?=null
            val rawImage = try { frame.acquireRawDepthImage16Bits() } catch(_:Exception) { null }
            if (rawImage != null) {
                depth = rawImage
                raw = true
                val rawConfidence = try { frame.acquireRawDepthConfidenceImage() } catch(_:Exception) { null }
                confidence = rawConfidence
                depthCopy = copyDepth(frame, rawImage, rawConfidence, true)
            } else {
                val automaticImage = try { frame.acquireDepthImage16Bits() } catch(_:Exception) { null }
                if (automaticImage != null) {
                    depth = automaticImage
                    depthCopy = copyDepth(frame, automaticImage, null, false)
                }
            }
            if(depthCopy==null && depthSupportStatus!="unsupported") return
            val frameTs=frame.timestamp; val rgbTs=cameraImage.timestamp
            val pose=serializePose(camera.pose).toList()
            cameraImage.close(); rgb=null; depth?.close(); depth=null; confidence?.close(); confidence=null
            pendingScanResult=null
            mainScope.launch(Dispatchers.Default) {
                try {
                    val jpeg=encodeYuv(nv21,rgbWidth,rgbHeight)
                    val depthMap: Map<String,Any>?=depthCopy?.let { q -> mapOf(
                        "width" to q.width,"height" to q.height,"imageTimestampNs" to q.imageTimestampNs,
                        "isRaw" to q.isRaw,"isReprojected" to q.isReprojected,
                        "valuesLittleEndian" to q.values,"confidence" to q.confidence,
                        "confidenceAvailable" to q.confidenceAvailable,"intrinsics" to q.intrinsics) }
                    val payload=mapOf("frameTimestampNs" to frameTs,"rgbTimestampNs" to rgbTs,
                        "rgbBytes" to jpeg,"rgbIntrinsics" to rgbIntr,"cameraPose" to pose,
                        "trackingState" to "tracking","depthSupport" to depthSupportStatus,"depth" to depthMap)
                    mainScope.launch { result.success(payload) }
                } catch(e:Exception) { mainScope.launch { result.error("ENCODE_ERROR",e.message,null) } }
            }
        } catch(_:NotYetAvailableException) {
            // Expected while ARCore warms up; retry the next rendered frame.
        } catch(e:Exception) {
            pendingScanResult=null
            mainScope.launch { result.error("FRAME_CAPTURE_ERROR",e.message,null) }
        } finally { rgb?.close(); depth?.close(); confidence?.close() }
    }

    private suspend fun getCameraPoseImpl(): PoseMessage {
        try {
            val frame = sceneView.session?.update()
            val cameraPose = frame?.camera?.pose
                ?: throw FlutterError("NO_CAMERA_POSE", "Camera pose is not available", null)
            return PoseMessage(matrix = serializePose(cameraPose).toList())
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("CAMERA_POSE_ERROR", e.message, null)
        }
    }

    private suspend fun getAnchorPoseImpl(anchorId: String): PoseMessage {
        try {
            // Look up by the anchor's local name (matches what Dart always sends),
            // not its cloud anchor id - most anchors are never uploaded and have none.
            val anchorNode = anchorNodesMap[anchorId]
                ?: throw FlutterError("ANCHOR_NOT_FOUND", "Anchor with ID $anchorId not found", null)
            val anchorPose = anchorNode.anchor?.pose
                ?: throw FlutterError("ANCHOR_NOT_FOUND", "Anchor with ID $anchorId not found", null)
            return PoseMessage(matrix = serializePose(anchorPose).toList())
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("ANCHOR_POSE_ERROR", e.message, null)
        }
    }

    private suspend fun snapshotImpl(): ByteArray {
        return try {
            suspendCancellableCoroutine { continuation ->
                val bitmap = Bitmap.createBitmap(
                    sceneView.width,
                    sceneView.height,
                    Bitmap.Config.ARGB_8888,
                )
                try {
                    val listener =
                        PixelCopy.OnPixelCopyFinishedListener { copyResult ->
                            if (copyResult == PixelCopy.SUCCESS) {
                                // PixelCopy's callback runs on the Handler we pass it below -
                                // the main looper, since PixelCopy requires either the main
                                // looper or a HandlerThread with an attached Surface, and we
                                // don't have the latter here. Synchronously PNG-encoding a
                                // full-resolution ARGB_8888 bitmap (commonly 10-20+ MB
                                // uncompressed on modern phone resolutions) directly in that
                                // callback used to block the main/UI thread for the entire
                                // encode, which can take hundreds of milliseconds and stalls
                                // rendering/input right when a snapshot is taken. Moving the
                                // compress() call to Dispatchers.Default keeps the main thread
                                // free while the encode runs.
                                mainScope.launch(Dispatchers.Default) {
                                    val byteStream = java.io.ByteArrayOutputStream()
                                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, byteStream)
                                    continuation.resume(byteStream.toByteArray())
                                }
                            } else {
                                continuation.resumeWithException(
                                    FlutterError("SNAPSHOT_ERROR", "Failed to capture snapshot", null),
                                )
                            }
                        }
                    PixelCopy.request(
                        sceneView,
                        bitmap,
                        listener,
                        Handler(Looper.getMainLooper()),
                    )
                } catch (e: Exception) {
                    continuation.resumeWithException(FlutterError("SNAPSHOT_ERROR", e.message, null))
                }
            }
        } catch (e: FlutterError) {
            throw e
        } catch (e: Exception) {
            throw FlutterError("SNAPSHOT_ERROR", e.message, null)
        }
    }

    private suspend fun showPlanesImpl(showPlanes: Boolean) {
        try {
            sceneView.apply {
                planeRenderer.isEnabled = showPlanes
            }
        } catch (e: Exception) {
            throw FlutterError("SHOW_PLANES_ERROR", e.message, null)
        }
    }

    override suspend fun addAnchor(anchor: AnchorMessage): Boolean {
        if (anchor.type.toInt() != 0) return false // only plane anchors are supported
        return try {
            val pose = deserializeArCorePose(anchor.transformation)
            val arAnchor = sceneView.session?.createAnchor(pose) ?: return false

            // AnchorNode owns the anchor's world pose and continuously follows
            // ARCore tracking updates. Do not overwrite it with a second local
            // transform; doing so applies the placement transform twice.
            val anchorNode = AnchorNode(sceneView.engine, arAnchor)
            sceneView.addChildNode(anchorNode)
            anchorNodesMap[anchor.name] = anchorNode
            true
        } catch (e: Exception) {
            Log.e(TAG, "Error in addAnchor: ${e.message}")
            false
        }
    }

    override suspend fun initGoogleCloudAnchorMode(): Boolean {
        return try {
            Log.d(TAG, "Initializing Cloud Anchor mode")
            sceneView.session?.let { session ->
                session.configure(session.config.apply {
                    cloudAnchorMode = Config.CloudAnchorMode.ENABLED
                })
            }
            true
        } catch (e: Exception) {
            Log.e(TAG, "Error initializing Cloud Anchor mode", e)
            mainScope.launch {
                sessionFlutterApi.onError("Error initializing cloud anchor mode: ${e.message}")
            }
            throw FlutterError("CLOUD_ANCHOR_INIT_ERROR", e.message, null)
        }
    }

    override suspend fun uploadAnchor(name: String): Boolean {
        val session = sceneView.session
            ?: throw FlutterError("SESSION_ERROR", "AR Session is not available", null)

        try {
            sceneView.configureSession { _, config ->
                config.cloudAnchorMode = Config.CloudAnchorMode.ENABLED
                config.updateMode = Config.UpdateMode.LATEST_CAMERA_IMAGE
            }
        } catch (e: Exception) {
            throw FlutterError("CLOUD_ANCHOR_CONFIG_ERROR", e.message, null)
        }

        if (!session.canHostCloudAnchor(sceneView.cameraNode)) {
            throw FlutterError("HOSTING_ERROR", "Insufficient visual data to host", null)
        }

        val anchorNode = anchorNodesMap[name]
            ?: throw FlutterError("ANCHOR_NOT_FOUND", "Anchor not found: $name", null)

        val cloudAnchorNode = CloudAnchorNode(sceneView.engine, anchorNode.anchor!!)
        val cloudAnchorId = suspendCancellableCoroutine<String?> { continuation ->
            cloudAnchorNode.host(session) { id, state ->
                if (state == CloudAnchorState.SUCCESS && id != null) {
                    continuation.resume(id)
                } else {
                    Log.e(TAG, "Failed to host cloud anchor: $state")
                    mainScope.launch { sessionFlutterApi.onError("Failed to host cloud anchor: $state") }
                    continuation.resume(null)
                }
            }
            sceneView.addChildNode(cloudAnchorNode)
        }

        if (cloudAnchorId == null) {
            throw FlutterError("HOSTING_ERROR", "Failed to host cloud anchor", null)
        }

        mainScope.launch {
            anchorFlutterApi.onCloudAnchorUploaded(
                CloudAnchorUploadedMessage(name = name, cloudAnchorId = cloudAnchorId),
            )
        }
        return true
    }

    override suspend fun downloadAnchor(cloudAnchorId: String): Boolean {
        val session = sceneView.session ?: run {
            mainScope.launch { sessionFlutterApi.onError("AR Session is not available") }
            throw FlutterError("SESSION_ERROR", "AR Session is not available", null)
        }

        val resolvedNode = suspendCancellableCoroutine<AnchorNode?> { continuation ->
            CloudAnchorNode.resolve(sceneView.engine, session, cloudAnchorId) { state, node ->
                if (!state.isError && node != null) {
                    continuation.resume(node)
                } else {
                    mainScope.launch { sessionFlutterApi.onError("Failed to resolve cloud anchor: $state") }
                    continuation.resume(null)
                }
            }
        }

        val node = resolvedNode
            ?: throw FlutterError("RESOLVE_ERROR", "Failed to resolve cloud anchor", null)
        sceneView.addChildNode(node)

        val anchorPose = node.anchor?.pose
        val anchorData = AnchorMessage(
            type = 0,
            // Native doesn't know the eventual Dart-assigned name yet; the cloud anchor
            // id is the best identifier available until Dart's onAnchorDownloadSuccess
            // response comes back.
            name = cloudAnchorId,
            transformation = anchorPose?.let { serializePose(it).toList() } ?: List(16) { 0.0 },
            cloudAnchorId = cloudAnchorId,
        )

        val anchorName = try {
            anchorFlutterApi.onAnchorDownloadSuccess(anchorData)
        } catch (e: Exception) {
            mainScope.launch {
                sessionFlutterApi.onError("Error registering downloaded anchor: ${e.message}")
            }
            throw FlutterError("DOWNLOAD_ANCHOR_ERROR", e.message, null)
        }

        anchorNodesMap[anchorName] = node
        return true
    }

    override fun getView(): View = rootLayout

    override fun dispose() {
        teardown()
    }

    // Guards teardown() against running twice: Dart calling ARSessionManager.dispose()
    // and the Flutter framework calling PlatformView.dispose() when the view is removed
    // both route here, and the documented usage is to call both in that order.
    private var isTornDown = false

    private fun teardown() {
        if (isTornDown) return
        isTornDown = true
        Log.i(TAG, "dispose: viewId=$viewId lifecycleState=${lifecycle.currentState}")
        scanChannel.setMethodCallHandler(null)
        meshChannel.setMethodCallHandler(null)
        pendingScanResult?.let { it.error("SESSION_DISPOSED", "AR view disposed", null) }
        pendingScanResult = null
        ARSessionHostApi.setUp(messenger, null, channelSuffix)
        ARObjectHostApi.setUp(messenger, null, channelSuffix)
        ARAnchorHostApi.setUp(messenger, null, channelSuffix)
        nodesMap.clear()
        deformableNodes.values.toList().forEach { node ->
            sceneView.removeChildNode(node)
            node.destroy()
        }
        deformableNodes.clear()
        deformableIndices.clear()
        sceneView.destroy()
        pointCloudNodes.toList().forEach { removePointCloudNode(it) }
        pointCloudModelInstances.clear()
    }

    /**
     * Implements [ARSessionHostApi] as a separate class rather than directly on
     * [ArView]: `ARSessionHostApi.dispose()` and [PlatformView.dispose] share the
     * same name but are unrelated contracts (one Dart-triggered, one
     * Flutter-framework-triggered), and Kotlin rejects a class that inherits two
     * conflicting `dispose()` members from different supertypes.
     */
    private inner class SessionApiHandler : ARSessionHostApi {
        override suspend fun initialize(config: SessionConfigMessage) = initSession(config)
        override suspend fun showPlanes(showPlanes: Boolean) = showPlanesImpl(showPlanes)
        override suspend fun dispose() = teardown()
        override suspend fun getAnchorPose(anchorId: String): PoseMessage = getAnchorPoseImpl(anchorId)
        override suspend fun getCameraPose(): PoseMessage = getCameraPoseImpl()
        override suspend fun snapshot(): ByteArray = snapshotImpl()
        override suspend fun disableCamera() = disableCameraImpl()
        override suspend fun enableCamera() = enableCameraImpl()
    }

    private fun getPointCloudModelInstance(): ModelInstance? {
        if (pointCloudModelInstances.isEmpty()) {
            pointCloudModelInstances =
                sceneView.modelLoader
                    .createInstancedModel(
                        assetFileLocation = "models/point_cloud.glb",
                        count = 1000,
                    ).toMutableList()
        }
        return pointCloudModelInstances.removeLastOrNull()
    }

    private fun addPointCloudNode(
        id: Int,
        position: Position,
        confidence: Float,
    ) {
        if (pointCloudNodes.size < 1000) { // Max point limit
            getPointCloudModelInstance()?.let { modelInstance ->
                val pointCloudNode =
                    PointCloudNode(
                        modelInstance = modelInstance,
                        id = id,
                        confidence = confidence,
                    ).apply {
                        this.position = position
                    }
                pointCloudNodes += pointCloudNode
                sceneView.addChildNode(pointCloudNode)
            }
        }
    }

    private fun removePointCloudNode(pointCloudNode: PointCloudNode) {
        pointCloudNodes -= pointCloudNode
        sceneView.removeChildNode(pointCloudNode)
        // Deliberately NOT calling pointCloudNode.destroy() here: Node.destroy() (via
        // ModelNode) destroys the FilamentInstance's own root entity
        // (ModelLoader.createInstancedModel constructs each ModelNode with
        // entity = modelInstance.root), permanently invalidating that pooled instance.
        // Since every <10fps point-cloud refresh removes and re-adds up to 1000 nodes,
        // destroying the entity here meant pointCloudModelInstances was drained (never
        // refilled) within the first refresh or two, after which every subsequent
        // refresh's getPointCloudModelInstance() call hit the
        // pointCloudModelInstances.isEmpty() branch and called createInstancedModel()
        // again - allocating a brand-new FilamentAsset (with its own point_cloud.glb
        // vertex/texture buffers, confirmed via decompiling ModelLoader.createInstancedModel:
        // it appends the new asset to ModelLoader's internal `models` list and never
        // reuses or destroys the previous one) roughly once per pool depletion, for as
        // long as showFeaturePoints stayed enabled. Those orphaned assets are only ever
        // cleaned up when the whole ArSceneView/ModelLoader is torn down
        // (ModelLoader.destroy() -> clear() -> destroyModel() for every tracked asset),
        // so this was an unbounded native/GPU memory leak for the lifetime of the AR
        // session. Returning the still-alive instance to the pool instead lets it be
        // reused on the next refresh, keeping the pool's total instance count bounded at
        // the original 1000 and eliminating the repeated asset allocation entirely.
        pointCloudModelInstances.add(pointCloudNode.modelInstance)
    }

    private fun makeWorldOriginNode(context: Context): Node {
        val axisSize = 0.1f
        val axisRadius = 0.005f

        val engine = sceneView.engine
        val materialLoader = MaterialLoader(engine, context)

        val rootNode = Node(engine = engine)

        val xNode = CylinderNode(
            engine = engine,
            radius = axisRadius,
            height = axisSize,
            materialInstance = materialLoader.createColorInstance(
                color = colorOf(1f, 0f, 0f, 1f),
                metallic = 0.0f,
                roughness = 0.4f
            )
        )

        val yNode = CylinderNode(
            engine = engine,
            radius = axisRadius,
            height = axisSize,
            materialInstance = materialLoader.createColorInstance(
                color = colorOf(0f, 1f, 0f, 1f),
                metallic = 0.0f,
                roughness = 0.4f
            )
        )

        val zNode = CylinderNode(
            engine = engine,
            radius = axisRadius,
            height = axisSize,
            materialInstance = materialLoader.createColorInstance(
                color = colorOf(0f, 0f, 1f, 1f),
                metallic = 0.0f,
                roughness = 0.4f
            )
        )

        rootNode.addChildNode(xNode)
        rootNode.addChildNode(yNode)
        rootNode.addChildNode(zNode)

        xNode.position = Position(axisSize / 2, 0f, 0f)
        xNode.rotation = Rotation(0f, 0f, 90f)

        yNode.position = Position(0f, axisSize / 2, 0f)

        zNode.position = Position(0f, 0f, axisSize / 2)
        zNode.rotation = Rotation(90f, 0f, 0f)

        return rootNode
    }

    private fun handleShowWorldOrigin(show: Boolean) {
        if (show) {
            if (worldOriginNode == null) {
                worldOriginNode = makeWorldOriginNode(viewContext)
            }
            worldOriginNode?.let { node ->
                sceneView.addChildNode(node)
            }
        } else {
            worldOriginNode?.let { node ->
                sceneView.removeChildNode(node)
            }
            worldOriginNode = null
        }
    }
}
