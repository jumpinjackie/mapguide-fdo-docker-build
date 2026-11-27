# MapGuide's rendering and stylization pipeline

**Audience:** a newly on-boarded developer working in `mapguide/MgDev` who understands FDO at the
level of "a feature source has feature classes, and a provider returns an `FdoIFeatureReader`", but
has not yet worked on rendering or stylization.

**Question answered:** how does a MapGuide map-image request turn a **series of FDO vector and raster
queries** into a **single composited image**?

**Answer in one paragraph:** the server allocates one `AGGRenderer`, a fixed-size 32-bit ARGB
framebuffer with an Anti-Grain Geometry (AGG) drawing context. It then walks the map's layers from
bottom to top. For each visible vector or raster layer it issues **one FDO `SelectFeatures` query**
(plus an extra pass per line symbolization / composite rendering pass in some cases), reads the
returned features one at a time into a `LineBuffer` in the map coordinate system, chooses a style for
each feature (a rule's filter is evaluated against the feature's properties), and makes immediate-mode
drawing calls
(`ProcessPolygon`, `ProcessPolyline`, `ProcessMarker`, `ProcessRaster`, `ProcessLabelGroup`) on the
shared renderer. All layers therefore draw into the **same** buffer, in layer order, which is what
"composites" them; labels are queued and drawn last, and the finished buffer is encoded to PNG/JPEG/GIF/
TIFF and returned as an `MgByteReader`.

This document describes that path end to end, names the classes and files involved, and points out the
places where the behaviour is less obvious than the summary above.

| Item | Value |
|------|-------|
| `mapguide/MgDev` working copy | `branches/4.0/MgDev` r10295 |
| `fdo` working copy | `branches/4.2` r8445 |
| Code analysed | `Server/src/Services/{Rendering,Mapping}`, `Common/Stylization`, `Common/Renderers`, `Common/MdfModel`, `Common/MapGuideCommon/{Controller,MapLayer}`, `Web/src/HttpHandler/HttpGetMapImage.cpp` |
| API/ABI mode at time of writing | `freeze` — this document is descriptive; it changes no shipped header or binding surface |

Source paths in this document are relative to `mapguide/MgDev` unless they begin with `docs/` or name
a top-level repository file such as `AGENTS.md`.

---

## Contents

1. [The short answer](#1-the-short-answer)
2. [The cast: objects and libraries you will meet](#2-the-cast-objects-and-libraries-you-will-meet)
3. [End-to-end at a glance](#3-end-to-end-at-a-glance)
4. [The request entry point](#4-the-request-entry-point)
5. [Setting up a render: `RenderMapInternal`](#5-setting-up-a-render-rendermapinternal)
6. [The layer loop: `MgMappingUtil::StylizeLayers`](#6-the-layer-loop-mgmappingutilstylizelayers)
7. [From a feature to draw calls: `DefaultStylizer`](#7-from-a-feature-to-draw-calls-defaultstylizer)
8. [The simple style model in detail](#8-the-simple-style-model-in-detail)
9. [The composite style model: `StylizationEngine`](#9-the-composite-style-model-stylizationengine)
10. [Anatomy of a raster](#10-anatomy-of-a-raster)
11. [Raster and grid stylization](#11-raster-and-grid-stylization)
12. [The backend: `AGGRenderer`](#12-the-backend-aggrenderer)
13. [The `SE_Renderer` contract: writing a new output backend](#13-the-se_renderer-contract-writing-a-new-output-backend)
14. [Labels and overposting](#14-labels-and-overposting)
15. [Selection and watermarks](#15-selection-and-watermarks)
16. [Encoding the output](#16-encoding-the-output)
17. [Tiles, metatiles, XYZ, UTFGrid and dynamic overlays](#17-tiles-metatiles-xyz-utfgrid-and-dynamic-overlays)
18. [Coordinate systems, units and scale](#18-coordinate-systems-units-and-scale)
19. [Caches, pools and performance](#19-caches-pools-and-performance)
20. [Where to change what](#20-where-to-change-what)
21. [Debugging and sharp edges](#21-debugging-and-sharp-edges)
- [Appendix A — worked trace of a two-layer map](#appendix-a--worked-trace-of-a-two-layer-map)
- [Appendix B — glossary](#appendix-b--glossary)

---

## 1. The short answer

There are three separable concerns, and it helps to keep them apart:

1. **Query** — an FDO vector/raster layer becomes one `MgFeatureReader` (wrapped as an
   `RS_FeatureReader`) via `MgFeatureService::SelectFeatures`. This is ordinary FDO.
2. **Symbolization** — MapGuide's own stylizer decides, per feature, which symbolization rule applies
   and turns the layer's style definition into concrete drawing primitives. FDO does **not** style
   anything; FDO only returns geometry and attributes.
3. **Composition** — a renderer draws those primitives into one raster buffer. Layers are painted in
   order into the same buffer; there is no intermediate per-layer image.

A map render is therefore not a graph that is evaluated at the end. It is an **immediate-mode draw
pass**: features are read, styles are evaluated, and pixels are written as the loop proceeds. The only
things deliberately deferred are labels (and point symbols marked "draw last"), because they must be
laid out against all the geometry before any of them is drawn.

The single composite image exists because exactly one `AGGRenderer` and one framebuffer are created per
request and every layer draws into it. Nothing in the classic path renders a layer to its own image and
merges later.

---

## 2. The cast: objects and libraries you will meet

### 2.1 Resource model versus runtime model

A MapGuide map is described by resources in the repository, parsed into **MdfModel** objects, and
executed through a **runtime map**:

| Layer | Type | Role |
|-------|------|------|
| `MapDefinition` | `Common/MdfModel/MapDefinition.h` | The authored map: coordinate system, background color, layer list, layer groups, watermarks. A `MapLayer` entry names a layer definition and carries visibility/grouping/legend settings. |
| `LayerDefinition` subclasses | `VectorLayerDefinition`, `GridLayerDefinition`, `DrawingLayerDefinition` | The authored layer: feature source, feature class, geometry property, filter, scale ranges and styles. |
| `VectorScaleRange` / `GridScaleRange` | `Common/MdfModel` | A scale band (`MinScale` .. `MaxScale`) containing the styles that apply in that band. Only the first matching range is used. |
| `FeatureTypeStyle` subclasses | `PointTypeStyle`, `LineTypeStyle`, `AreaTypeStyle`, `CompositeTypeStyle` | The style for one kind of geometry (or the composite symbol model). Each contains `Rule`s. |
| `Rule` subclasses | `PointRule`, `LineRule`, `AreaRule`, `CompositeRule` | A style plus an FDO filter expression. The first rule whose filter evaluates true for a feature wins. |
| `Symbolization` | `PointSymbolization2D`, `LineSymbolization2D`, `AreaSymbolization2D`, `CompositeSymbolization` | The actual paint description (fill, stroke, marker, or a list of symbol instances). |
| `SymbolDefinition` | `SimpleSymbolDefinition`, `CompoundSymbolDefinition` | Reusable symbols stored as resources; referenced by id from composite styles. |
| `MgMap` / `MgMapBase` | `Common/PlatformBase/MapLayer`, `Common/MapGuideCommon/MapLayer/Map.cpp` | The **runtime** map: a `MapDefinition` materialized into ordered `MgLayer` objects with display order, plus current view center, scale, DPI, SRS and meters-per-unit. This is what the rendering service receives. |
| `MgLayerBase` | `Common/PlatformBase/MapLayer/LayerBase.cpp` | Runtime layer: resource id, name, visibility, selectability, display order, group, legend state. |

`MgMap` is the important boundary. The rendering service never re-parses the `MapDefinition` to get
the layer list; it uses `map->GetLayers()`, which is already ordered and carries the effective display
order. `MgMap::Create` assigns `displayOrder` starting at `LAYER_ZORDER_TOP` (100) and incrementing by
`LAYER_ZORDER_INCR` (100) for each layer in the definition (`Common/PlatformBase/MapLayer/MapBase.h`).
Because later-drawn pixels are on top, and the stylizer walks the collection **in reverse**, the first
layer in the map definition is painted last and appears on top. That is the MapGuide convention.

### 2.2 The three style vocabularies

The code uses three overlapping "style" vocabularies. Confusing them is the most common source of
misreading:

| Vocabulary | Representative types | Produced by | Consumed by | Units |
|------------|----------------------|-------------|-------------|-------|
| **MdfModel** (authored) | `AreaSymbolization2D`, `LineSymbolization2D`, `PointSymbolization2D`, `CompositeSymbolization`, `Fill`, `Stroke`, `Symbol`, `TextSymbol` | `MdfParser` from the layer definition XML | The stylizers | Usually expressions, not numbers |
| **RS_** (simple, resolved) | `RS_FillStyle`, `RS_LineStroke`, `RS_MarkerDef`, `RS_TextDef`, `RS_LabelInfo` | `GeometryAdapter::ObtainStyle` / `Convert*` | `Renderer::ProcessPolygon` / `ProcessPolyline` / `ProcessMarker` / `ProcessLabelGroup` | Mapping or device units, already evaluated |
| **SE_** (screen-space) | `SE_RenderStyle` (`SE_RenderPointStyle`, `SE_RenderLineStyle`, `SE_RenderAreaStyle`), `SE_RenderPrimitive` (`SE_Polygon`, `SE_Polyline`, `SE_Text`, `SE_Raster`) | `SE_StyleVisitor` + `SE_Style::evaluate` | `SE_Renderer::ProcessPoint` / `ProcessLine` / `ProcessArea` | Screen units (pixels), fully resolved |

The `RS_` path is the older "simple style" model (a layer with `PointTypeStyle`/`LineTypeStyle`/
`AreaTypeStyle`). The `SE_` path is the "composite style" model (`CompositeTypeStyle` with reusable
symbol definitions). Both converge on the same `Renderer` drawing calls.

### 2.3 The rendering services

| Type | File | Role |
|------|------|------|
| `MgRenderingService` | `Common/MapGuideCommon/Services/RenderingService.h` | Client-facing interface. In a web-tier request this is a proxy that marshals the call to the server. |
| `MgServerRenderingService` | `Server/src/Services/Rendering/ServerRenderingService.cpp` | The server implementation: view math, renderer/stylizer setup, layer loop, selection, watermarks, encoding. |
| `MgOpRenderMap` (and siblings) | `Server/src/Services/Rendering/OpRenderMap.cpp`, `OpRenderTile*.cpp`, `OpRenderDynamicOverlay.cpp` | Operation handlers that decode the request packet, call the service, and stream the result back. |
| `MgMappingUtil` | `Server/src/Services/Mapping/MappingUtil.cpp` | Layer orchestration on the server: resolves layer definitions, builds FDO queries, calls the stylizer. Also used by the mapping service for runtime maps and legends. |
| `DefaultStylizer` | `Common/Stylization/DefaultStylizer.cpp` | The stylizer used for every standard layer type. |
| `AGGRenderer` | `Common/Renderers/AGGRenderer.cpp` | The raster renderer. |

---

## 3. End-to-end at a glance

The request path:

```mermaid
sequenceDiagram
    participant C as Client
    participant H as MgHttpGetMapImage
    participant T as MgHtmlController
    participant S as MgServerRenderingService
    participant Q as MgFeatureService (FDO)
    participant Y as DefaultStylizer
    participant R as AGGRenderer

    C->>H: OPERATION=GETMAPIMAGE
    H->>T: GetMapImage(map, selection, format)
    T->>S: RenderMap(map, selection, format, ...)
    S->>R: StartMap(extent, scale, dpi, metersPerUnit)
    loop each layer, bottom to top
        S->>Q: SelectFeatures(spatial filter + layer filter)
        Q-->>S: MgFeatureReader
        S->>Y: StylizeVectorLayer(layerDef, reader, ...)
        loop each feature
            Y->>Y: pick rule, evaluate symbolization
            Y->>R: ProcessPolygon / ProcessPolyline / ProcessMarker
            Y->>R: ProcessLabelGroup (deferred)
        end
        Note over S,Y: raster layers: RESAMPLE query then ProcessRaster
    end
    S->>R: RenderSelection / RenderWatermarks
    S->>R: EndMap()  (blasts all queued labels)
    S->>R: Save(format)  (encode framebuffer)
    R-->>C: MgByteReader (PNG/JPEG/GIF/TIFF)
```

The component relationships:

```mermaid
flowchart TD
    A[HttpGetMapImage] --> B[MgHtmlController::GetMapImage]
    B --> C[MgServerRenderingService::RenderMap]
    C --> D[RenderMapInternal]
    D --> E[AGGRenderer::StartMap]
    D --> F[RenderLayers]
    F --> G[MgMappingUtil::StylizeLayers]
    G --> H[MgFeatureService::SelectFeatures]
    H --> I[RSMgFeatureReader]
    I --> J[DefaultStylizer]
    J --> K{style model}
    K -->|simple| L[GeometryAdapter to RS styles]
    K -->|composite| M[StylizationEngine to SE styles]
    L --> N[Renderer Process calls]
    M --> N
    N --> O[AGGRenderer framebuffer]
    D --> P[RenderSelection]
    D --> Q[RenderWatermarks]
    D --> R[AGGRenderer::EndMap blasts labels]
    R --> S[AGGRenderer::Save encodes image]
```

---

## 4. The request entry point

For the viewer/MapAgent path, the HTTP operation `GETMAPIMAGE` is dispatched to
`MgHttpGetMapImage::Execute` (`Web/src/HttpHandler/HttpGetMapImage.cpp`). It:

1. opens the runtime map (`map->Open(resourceService, mapName)`) or creates one from a map definition
   resource (`map->Create(...)`) if no `MAPNAME`/session was supplied;
2. opens the matching `MgSelection` when a map name and session exist;
3. calls `MgHtmlController::GetMapImage` (`Common/MapGuideCommon/Controller/HtmlController.cpp`),
   which applies view commands (pan/zoom/layer visibility) to the `MgMap` and then calls
   `service->RenderMap(map, selection, format, bKeepSelection, bClip, selectionColor)`.

`RenderMap` is overloaded many times; they all normalize to a center+scale or extent+size call, which
finally reaches `MgServerRenderingService::RenderMap` and then `RenderMapInternal`. Over the wire the
operation is one of `MgRenderingServiceOpId::RenderMap1`..`RenderMap7` (see
`Common/MapGuideCommon/Services/RenderingDefs.h`); the version number selects the argument shape.

The renderer is not chosen by the format. There is one raster renderer, `AGGRenderer`; the format only
selects the encoder at the end (`CreateImageFromRenderer`). Other renderer implementations exist in
`Common/Renderers` (`DWFRenderer`, `KmlRenderer`, `EPlotRenderer`, `UTFGridRenderer`) but they serve
different output channels, not the standard map-image request.

---

## 5. Setting up a render: `RenderMapInternal`

`RenderMapInternal` (`Server/src/Services/Rendering/ServerRenderingService.cpp`) is the shared entry
point for map images, tiles, dynamic overlays, and the render side of metatiling. (Metatile subtiles
are cropped from the metatile framebuffer by `RenderTileFromMetaTile`, which does not call it.) It
does the following, in order:

1. **Pin the scale** — `map->SetViewScale(scale)`.
2. **Resolve the map coordinate system** — `m_pCSFactory->Create(map->GetMapSRS())`. Failure is caught
   deliberately: the map still renders, and each layer that needs a transform fails independently.
3. **Create the symbol managers** — `RSMgSymbolManager` (for `RS_MarkerDef` W2D symbols used by the
   simple model) and `SEMgSymbolManager` (for `SymbolDefinition` resources used by the composite
   model). Both read from `MgResourceService` and cache their results.
4. **Create the stylizer** — `DefaultStylizer ds(&semgr)`.
5. **Describe the view** — `RS_MapUIInfo(sessionId, mapName, mapObjectId, srs, units, bgcolor, centerX,
   centerY, scale)`.
6. **Start the renderer** — `dr->StartMap(&mapInfo, extent, scale, dpi, metersPerUnit, NULL)`.
7. **Run the passes** — `RenderLayers`, then `RenderSelection`, then `RenderWatermarks`, each guarded
   by the `MgRenderingOptions` behaviour flags.
8. **Finish** — `dr->EndMap()` (which draws queued labels), then `CreateImageFromRenderer` →
   `dr->Save(...)`.

### 5.1 View to extent

The extent passed to `StartMap` is in the map coordinate system (MCS). For the center+scale overload:

```
unitsPerPixel = 0.0254 / dpi / metersPerUnit          // MCS units per pixel
halfWidthMCS  = 0.5 * width  * unitsPerPixel * scale
halfHeightMCS = 0.5 * height * unitsPerPixel * scale
extent        = center +/- (halfWidthMCS, halfHeightMCS)
```

`scale` is the map scale ratio (1:N), `dpi` the output resolution, `metersPerUnit` the MCS unit.

### 5.2 `StartMap`: the world-to-screen transform

`AGGRenderer::StartMap` (`Common/Renderers/AGGRenderer.cpp`) turns that extent into an affine
world-to-screen transform and stores both directions:

- It aspect-fits the extent into the pixel buffer: if the display aspect ratio is wider than the map
  aspect ratio it fits height, otherwise width.
- `m_xform` maps MCS → pixels; `m_ixform` maps pixels → MCS.
- `m_drawingScale = mapScale * (0.0254 / dpi) / metersPerUnit` — **MCS units per pixel**. This is what
  geometry and text code uses for arc tessellation and screen-size conversion.
- It calls `m_labeler->StartLabels()` and `InitFontEngine(this)`.

The renderer's `GetBounds()` returns the same MCS extent later, which is what the layer loop uses as
its query window.

---

## 6. The layer loop: `MgMappingUtil::StylizeLayers`

`RenderLayers` delegates the whole per-layer workload to
`MgMappingUtil::StylizeLayers` (`Server/src/Services/Mapping/MappingUtil.cpp`). This is the function to
read first if you want to understand "one layer becomes one query and one series of draw calls".

It iterates the supplied collection **from `GetCount()-1` down to `0`**:

```cpp
for (int i = layers->GetCount()-1; i >= 0; i--)
```

So the last layer in the collection is drawn first (bottom) and the first is drawn last (top). With the
collection already in map-definition order, this means **the first layer in the map definition is on
top**.

For each layer it:

1. Skips invisible layers (unless this is a selection pass) and, when `checkRefreshFlag` is set, layers
   that do not need a refresh.
2. Resolves the layer's `LayerDefinition` through `MgCacheManager::GetResourceLayerDefinitionCacheItem`
   — parsed `MdfModel` objects, cached by resource id.
3. Builds `RS_LayerUIInfo` (name, resource id, object id, selectable, visible, editable, group,
   legend settings, negated display order) and, for vector/grid layers, `RS_FeatureClassInfo` (feature
   class, feature source, geometry property, property mappings).
4. Dispatches on the definition type: `VectorLayerDefinition`, `GridLayerDefinition`, or
   `DrawingLayerDefinition`.
5. Wraps the whole layer in a `MG_SERVER_MAPPING_SERVICE_CATCH`: a failing layer is logged and skipped;
   the rest of the map still renders. (There is a `TODO` for RFC64 to make this configurable.)

### 6.1 Vector layers: the FDO query

For `VectorLayerDefinition* vl`:

1. **Scale range** — `Stylizer::FindScaleRange(*vl->GetScaleRanges(), scale)` returns the first range
   whose `[MinScale, MaxScale)` contains the map scale. If there is no matching range and this is a
   selection pass, the first range is temporarily coerced to `[0, MAX_MAP_SCALE]` so selected features
   still draw.
2. **Query window** — `RS_Bounds extent = dr->GetBounds()` (MCS). When `expandExtents` is true (tiles),
   `ComputeStylizationOffset` grows the window by the largest constant line width/label size, so
   features whose stroke would reach into the tile are not missed.
3. **Coordinate transform** — `TransformCache::GetLayerToMapTransform(transformCache, featureName,
   featureResourceId, dstCs, csFactory, svcFeature, true)`. This asks the feature service for the
   feature class's spatial context, builds an `MgCSTrans` from layer CS to map CS, and caches it for the
   life of the operation. If the layer has no spatial context, `xformer` is `NULL` and geometry is
   assumed to be already in MCS.
4. **Query construction** — `ExecuteFeatureQuery` (`MappingUtil.cpp`):
   - builds an `MgFeatureQueryOptions`;
   - builds the request envelope as a polygon in MCS and transforms it into the layer CS with a
     `map→layer` `MgCoordinateSystemTransform`;
   - `SetSpatialFilter(geometryProperty, polygon, EnvelopeIntersects)`, falling back to `Intersects`
     if the provider rejects envelope-intersects (the code does not query capabilities first);
   - `SetFilter(vl->GetFilter())` when the layer has an author filter;
   - if an **override filter** is supplied (selection), it replaces both the spatial filter and the
     layer filter — the comment explains this is a workaround for SHP filter evaluation and is only
     safe because override filters select by id;
   - `svcFeature->SelectFeatures(featResId, vl->GetFeatureName(), options)`.
5. **Adaptation** — the returned `MgFeatureReader` is wrapped in `RSMgFeatureReader`, which presents
   the `RS_FeatureReader` interface the stylizer expects and decodes AGF geometry into `LineBuffer`,
   applying the layer→map transform and any required polygon orientation.
6. **Draw** — if the internal `FdoIFeatureReader` is non-null:

   ```cpp
   dr->StartLayer(&layerInfo, &fcinfo);
   ds->StylizeVectorLayer(vl, dr, rsReader, xformer, scale, NULL, NULL);
   dr->EndLayer();
   ```

   Note the check is on the *FDO reader*, not on the wrapper: a provider that returns an empty but
   valid reader still causes a `StartLayer`/`EndLayer` pair with no features.

`RSMgFeatureReader::Reset()` closes and **re-executes** the query (it does not rewind a cursor). That
matters for the multi-pass paths in [§8](#8-the-simple-style-model-in-detail) and
[§9](#9-the-composite-style-model-stylizationengine).

### 6.2 Raster/grid layers: the FDO query

For `GridLayerDefinition* gl`:

1. `Stylizer::FindScaleRange` on the grid scale ranges.
2. The same `TransformCache` lookup. Unlike the vector path, if `layerCs` is null or equal to the map
   CS, `xformer` is explicitly set to `NULL`.
3. The request extent is clipped to the **spatial context extent** when one is available, so providers
   that reject out-of-range requests are not asked for data outside their domain.
4. Pixel dimensions for the request are derived from the clipped extent and the MCS-units-per-pixel
   ratio.
5. `ExecuteRasterQuery` (`MappingUtil.cpp`) builds an `MgFeatureQueryOptions` whose computed property
   `clipped_raster` is an FDO `RESAMPLE(<rasterProperty>, minX, minY, maxX, maxY, height, width)` call,
   with a spatial filter and the layer filter. **The `RESAMPLE` function is how MapGuide controls the
   resolution and extent of the raster that comes back**; without it the provider could return the
   native raster, which might be far larger than the requested image.
6. The result is again an `RSMgFeatureReader`; `RS_FeatureReader::GetRasterPropName()` returns
   `"clipped_raster"`.
7. `ds->StylizeGridLayer(gl, dr, rsReader, xformer, scale, NULL, NULL)`.

A global recursive mutex (`sg_fdoRfpMutex`) can serialize the raster query when
`RenderingServiceProperties/GlobalRasterStylizationLockEnabled` is true (the default). This exists
because FDO RFP reference counting was historically not thread-safe; see the comment in the code.

### 6.3 Drawing layers

For `DrawingLayerDefinition* dl`: check `minScale <= scale < maxScale`, read the section's
`CoordinateSpace` from the resource content to build an `MgCSTrans` if needed, fetch the DWF section
with `svcDrawing->GetSection(resId, dl->GetSheet())`, then:

```cpp
dr->StartLayer(&layerInfo, NULL);
ds->StylizeDrawingLayer(dl, dr, &is, xformer, scale);
dr->EndLayer();
```

`DefaultStylizer::StylizeDrawingLayer` simply calls `renderer->AddDWFContent(...)`. For `AGGRenderer`
this parses the DWF package and replays its graphics into the framebuffer
(`AGGRenderer::AddDWFContent`). There is no FDO feature query on this path.

### 6.4 Per-layer failure isolation

The `MG_SERVER_MAPPING_SERVICE_CATCH` block logs `MgStylizeLayerFailedException` with the layer name and
the inner exception, then continues. At the time of writing the `throw` is commented out
("could throw here depending on a serverconfig setting (RFC64)"). The practical consequence is that a
map can render successfully while one layer is missing because its query failed. When a layer is
unexpectedly blank, read the server log before assuming the style is wrong.

---

## 7. From a feature to draw calls: `DefaultStylizer`

`DefaultStylizer` (`Common/Stylization/DefaultStylizer.cpp`) is a `Stylizer` implementation. The base
class (`Common/Stylization/Stylizer.h`) defines the four entry points:

- `StylizeVectorLayer`
- `StylizeGridLayer`
- `StylizeDrawingLayer`
- `StylizeWatermark`

`DefaultStylizer::StylizeVectorLayer` does three things:

1. Finds the scale range again (the server already checked, but the stylizer is also usable directly).
2. Sets the renderer's `LineBuffer` pool (`renderer->SetBufferPool(&m_lbPool)`).
3. Chooses between **composite** and **simple** processing:
   - If *any* `FeatureTypeStyle` is a `CompositeTypeStyle`, it calls
     `m_styleEngine->StylizeVectorLayer(...)` and ignores the simple styles. A composite style wins
     outright; it is not composited with the simple ones.
   - Otherwise, if the first type style is a `LineTypeStyle` and
     `renderer->RequiresCompositeLineStyleSeparation()` is true, it does the multi-pass line handling
     described in [§8](#8-the-simple-style-model-in-detail).
   - Otherwise it calls `StylizeVLHelper(...)` once.

After either path it calls `ClearAdapters()` and `m_styleEngine->ClearCache()`: adapters and the style
engine cache per-layer theming and symbol state that must not leak into the next layer.

### 7.1 Scale range and `FeatureTypeStyle`

`VectorScaleRange::GetFeatureTypeStyles()` is an ordered collection. For each feature, `StylizeVLHelper`
calls **every** feature type style in the range, and each adapter/engine ignores styles that do not
match its geometry kind. So a range may contain a point style, a line style and an area style
side by side; each feature is offered to all of them. Within one `FeatureTypeStyle`, rule order matters:
the first rule whose filter passes is the one used.

### 7.2 Geometry: `LineBuffer`

Feature geometry is read with `RS_FeatureReader::GetGeometry(gpName, lb, xformer, orientation)`. For the
server path, `RSMgFeatureReader::GetGeometry` (`Server/src/Services/Mapping/RSMgFeatureReader.cpp`):

1. gets the raw AGF bytes from `MgFeatureReader::GetGeometry`;
2. peeks at the geometry type;
3. for polygon geometries when the renderer has a preferred orientation, re-orients the polygon
   (`FdoSpatialUtility::FixPolygonVertexOrder`) before loading;
4. calls `LineBuffer::LoadFromAgf(data, size, xformer)`.

`LineBuffer` (`Common/Stylization/LineBuffer.h`) is MapGuide's internal geometry container: an array of
x/y/z points, plus contour counts and geometry counts, plus optional arc records for tessellated curve
segments. It is deliberately not `FdoIGeometry`: it is compact, pool-allocated, and has the geometry
operations the stylizer needs (`Clip`, `Centroid`, `ExtractGeometry`, bounds). `LoadFromAgf` applies the
layer→map transform while loading.

`StylizeVLHelper` allocates the buffer from `LineBufferPool`, sets the drawing scale (arc tessellation),
reads each feature, and frees the buffer back to the pool. Multi-geometries are split into their
component geometries and each component is stylized with the adapter for its own type.

### 7.3 Rule evaluation and the expression engine

Both models evaluate **FDO filter expressions** against the current feature:

- The simple adapters call `GeometryAdapter::ExecFdoFilter(&rule->GetFilter())`, which parses and caches
  an `FdoFilter` keyed by the MDF string pointer, then runs `m_exec->ProcessFilter(filter)`.
- The composite engine parses each rule's filter once into `SE_Rule::filter` and runs it with the same
  expression engine.

The expression engine is created per reader by `ExpressionHelper::GetExpressionEngine(renderer, reader)`
(`Common/Stylization/ExpressionHelper.cpp`). It is an `FdoExpressionEngine` extended with MapGuide
functions that style expressions can call:

| Function | Purpose |
|----------|---------|
| `IF`, `LOOKUP`, `RANGE`, `DECAP`, `ARGB`, `HTMLCOLOR` | Value/style logic and colour construction |
| `FEATURECLASS`, `FEATURESOURCE`, `FEATUREID` | Current feature class/source/id |
| `LAYERID`, `LAYERDEFINITION`, `MAPNAME`, `SESSION` | Current layer/map/session context |
| `MAPSCALE`, `MAPCENTERX`, `MAPCENTERY` | View context |
| `URLENCODE` | Tooltip/URL encoding |

Style properties (`Fill` colour, `Stroke` width, `TextSymbol` text, marker size, etc.) are strings that
may be either constants or expressions. `GeometryAdapter::EvalDouble/EvalColor/EvalString/EvalBoolean`
run them against the feature. A style whose properties all evaluate to constants is marked
**cacheable** and cached by MDF pointer; a style with an expression is re-evaluated per feature.

### 7.4 The geometry adapters

`DefaultStylizer::FindGeomAdapter` caches one adapter per FDO geometry type:

| Geometry type | Adapter |
|---------------|---------|
| `Point`, `MultiPoint` | `PointAdapter` |
| `LineString`, `MultiLineString`, `CurveString`, `MultiCurveString` | `PolylineAdapter` |
| `Polygon`, `MultiPolygon`, `CurvePolygon`, `MultiCurvePolygon` | `PolygonAdapter` |

Raster data does not go through `FindGeomAdapter`; `StylizeGridLayer` uses `RasterAdapter` directly.

Each adapter's `Stylize(...)` has the same shape:

1. ignore the style if it is not the matching type;
2. walk the rules and take the first whose filter passes;
3. evaluate the symbolization into an `RS_*` style (cached if constant);
4. optionally clip the geometry to the map bounds (expanded by a clip offset so strokes on clipped
   edges do not appear);
5. `renderer->StartFeature(features, initialPass, tooltip, url, theme, zOffset, zExtrusion, elevType)`;
6. make one or more `Process*` calls;
7. add a label to the deferred label manager, if the rule has one.

---

## 8. The simple style model in detail

The simple model maps one `MdfModel` symbolization to one `RS_*` style and calls the renderer directly.

| Feature type style | Symbolization | Adapter | Renderer calls |
|--------------------|---------------|---------|----------------|
| `PointTypeStyle` | `PointRule` → `PointSymbolization2D` → `Symbol` | `PointAdapter` | `ProcessMarker` (with `allowOverpost`), then `ProcessLabelGroup` |
| `LineTypeStyle` | `LineRule` → one or more `LineSymbolization2D` | `PolylineAdapter` | one `ProcessPolyline` per stroke, then `ProcessLabelGroup` |
| `AreaTypeStyle` | `AreaRule` → `AreaSymbolization2D` | `PolygonAdapter` | `ProcessPolygon` (fill + outline), then `ProcessLabelGroup` |

Details worth knowing:

- **Area** — `PolygonAdapter` evaluates the `AreaSymbolization2D` into an `RS_FillStyle` (foreground,
  background, pattern, outline stroke). It clips the polygon to `renderer->GetBounds()` expanded by the
  outline's device width, so a thick outline on a feature crossing the edge is not cut off. The label
  is placed at the polygon centroid (`LineBuffer::Centroid(ctArea, ...)`).
- **Line** — `PolylineAdapter` evaluates every `LineSymbolization2D` in the rule into an `RS_LineStroke`
  and draws them in order (`ProcessPolyline`). The `DefaultStylizer` special case mentioned in
  [§7](#7-from-a-feature-to-draw-calls-defaultstylizer) then
  applies to renderers that request it: the strokes are temporarily removed from the layer definition,
  and the **entire reader is re-executed once per stroke**, with `features->Reset()` between passes.
  This is a deliberate visual improvement for line styles with multiple strokes, but it is a real cost
  (`Reset()` re-runs the FDO query). The default `SE_Renderer::RequiresCompositeLineStyleSeparation()`
  returns `true`; `AGGRenderer` does not override it, so the AGG map-image path does take the
  multi-pass route. `KmlRenderer` overrides it to `false`.
- **Point** — `PointAdapter` evaluates the marker and calls `ProcessMarker`. The renderer may return the
  marker's actual on-screen bounds, which the adapter uses to place the label in one of eight candidate
  positions. If there is no marker, or the point style is set to "display as text", the label itself is
  the symbol and is sent with `RS_OverpostType_All` and the exclusion flag taken from `AllowOverpost`.
- **Multiple type styles** — every style in the scale range gets a chance at every feature
  ([§7.1](#71-scale-range-and-featuretypestyle)). A
  feature can therefore be drawn by more than one `Process*` call (for example a fill style and a
  separate label-only style).
- **Selection override** — when the renderer is in selection mode, the simple adapters substitute
  `AGGRenderer::m_selFill` for the authored fill/outline, and the composite path uses `SE_Renderer`'s
  `m_selLineStroke`, `m_selFillColor`, `m_textForeColor` and `m_textBackColor`. This is why a selection
  pass can re-use the same layer definitions without rewriting them.

---

## 9. The composite style model: `StylizationEngine`

The composite model (`CompositeTypeStyle`) is what the modern MapGuide authoring tools produce. It is
more powerful and more indirect: a rule's `CompositeSymbolization` is a list of `SymbolInstance`s, each
of which references a reusable `SymbolDefinition` resource and carries usage context, scale, offsets,
and a rendering pass. `StylizationEngine` (`Common/Stylization/StylizationEngine.cpp`) and
`SE_StyleVisitor` (`Common/Stylization/SE_StyleVisitor.cpp`) implement it.

### 9.1 Symbol definitions and symbol instances

| Concept | Class | Meaning |
|---------|-------|---------|
| Symbol def | `SimpleSymbolDefinition` | One or more `GraphicElement`s (`Path`, `Image`, `Text`) plus a resize box, all in millimetres |
| Symbol def | `CompoundSymbolDefinition` | A list of `SimpleSymbolDefinition` entries combined into one symbol |
| Symbolization | `CompositeSymbolization` | A list of `SymbolInstance`s |
| Instance | `SymbolInstance` | `SymbolDefinition` reference + usage context (point/line/area) + scale + insertion offset + absolute offset + render pass + geometry context + positioning algorithm |

`SEMgSymbolManager` (`Server/src/Services/Mapping/SEMgSymbolManager.cpp`) resolves symbol definition
resource ids through `MgResourceService`, parses the XML with `MdfParser::SAX2Parser`, and caches both
definitions and referenced image data. A failed lookup is cached as a sentinel so it is not retried
per feature.

### 9.2 The pass loop

`StylizationEngine::StylizeVectorLayer` collects all `CompositeTypeStyle`s in the range, then runs a
nested **rendering-pass loop**:

```mermaid
flowchart TD
    S[start at pass 0] --> R[reset the reader and read every feature]
    R --> T[for each feature and composite type style: Stylize]
    T --> N{any style asked for a later pass?}
    N -->|yes| P[advance to the next pass]
    P --> R
    N -->|no| E[done]
```

Concretely: for each pass it calls `reader->Reset()` (which re-runs the query) and re-reads all
features. Instances and styles carry a `renderPass` expression; negative passes are treated as pass 0.
This is how a symbol can draw a casing first and a fill on top, or draw several symbol instances in a
controlled order. The number of passes is data-driven, so a composite style can turn one query into
several.

For each feature and each composite type style, `StylizationEngine::Stylize`:

1. compiles (once per type style) a rule cache: each rule's `FdoFilter` and its `SE_SymbolInstance`
   list produced by `SE_StyleVisitor::Convert`;
2. picks the first rule whose filter passes;
3. calls `StartFeature`;
4. evaluates each matching symbol instance's `scale`, `renderPass`, `geomContext`, `drawLast`, and
   positioning algorithm into an `SE_EvalContext`;
5. calls `style->evaluate(&evalCtx)` to turn expressions into constant screen-space values;
6. optionally clips the feature geometry, using `GetClipOffset` to size the clip margin from the style's
   primitives;
7. calls `style->apply(&applyCtx)`, which dispatches to `SE_Renderer::ProcessPoint`,
   `ProcessLine` or `ProcessArea` (or to a custom label layout when a positioning algorithm is set);
8. after all type styles have run for the feature, calls `EndFeature`.

### 9.3 Style evaluation to screen space

`SE_StyleVisitor::Convert` turns the authored graphic elements into `SE_SymbolInstance` / `SE_Style`
objects. `SE_Style` holds `SE_Primitive`s (`SE_Polygon`, `SE_Polyline`, `SE_Text`, `SE_Raster`) with
expressions, in millimetres. `SE_Style::evaluate` resolves them against the feature into an
`SE_RenderStyle` in screen units. The comment block in `StylizationEngine::Stylize` describes the
transform stacks in full; the important consequences are:

- Symbol geometry is authored in millimetres and y-up, so it is multiplied by the appropriate
  millimetre→screen-unit factor and y-inverted when the renderer is y-down.
- Point symbols get `[T_feature][offset][rotation][insertion offset][scale]`; line and area symbols
  apply the symbol along the geometry rather than at a single point.
- Line styles can be "overlap wrap", "overlap direct" or "overlap none", which decide how symbols are
  distributed around vertices and how they repeat.
- Area styles can tile a symbol across the polygon via `SE_AreaPositioning`.

### 9.4 `SE_Renderer`

`SE_Renderer` (`Common/Stylization/SE_Renderer.h/.cpp`) is the abstract half of the renderer that knows
screen-space styles but not how to draw pixels. It implements:

- `ProcessPoint` — transform each point, then `DrawSymbol`, or `AddLabel` if the style is `drawLast`.
- `ProcessLine` — a fast path for a solid straight line (`DrawScreenPolyline`), otherwise line layout
  (`ProcessLineOverlapWrap/Direct/None`) places symbols along the line and calls `DrawSymbol`.
- `ProcessArea` — a fast path for a solid fill (`DrawScreenPolygon`), otherwise `SE_AreaPositioning`
  places symbols across the polygon and each is drawn with `DrawSymbol`.
- `DrawSymbol` — walks the `SE_RenderPrimitive` list: polygons/polylines call
  `DrawScreenPolygon`/`DrawScreenPolyline`; text calls `ProcessSELabelGroup` (deferred); images/raster
  call `DrawScreenRaster`.
- `AddLabel`/`ProcessSELabelGroup` — clone the render style and hand it to the label manager.
- Selection-mode substitution and exclusion-region tracking.

Its pure-virtual `DrawScreen*` methods are what `AGGRenderer` implements with AGG.

---

## 10. Anatomy of a raster

This section steps back from MapGuide and explains what a raster *is*, because the raster half of the
pipeline is hard to read otherwise. Everything here is then mapped back to the FDO and MapGuide types
in [§10.8](#108-how-fdo-and-mapguide-represent-a-raster).

### 10.1 A raster is a grid of values, placed on the map

A raster is a rectangular array of **cells** (also called **samples**, or **pixels** when displayed).
Each cell covers a small area of the ground and holds one or more values. A single GeoTIFF of elevation
is one array of numbers; an orthophoto is an array where each cell holds a colour.

Three pieces of information make a raster a map layer rather than an image file:

| Piece | Meaning | Example |
|-------|---------|---------|
| **Width × height** | number of columns and rows | 4096 × 4096 cells |
| **Extent** | the bounding rectangle on the ground, in the layer's coordinate system | 500000..510000 m E, 5000000..5010000 m N |
| **Cell size / resolution** | ground size of one cell, derived from extent ÷ dimensions | 2.44 m per cell |

The grid is **georeferenced** by a mapping from (column, row) to (x, y). In the simple, axis-aligned
case that MapGuide's raster path assumes, the extent and dimensions are enough: cell *i* starts at
`minx + i * cellWidth`, and row *j* from the top starts at `maxy - j * cellHeight`. FDO returns the
extent as an envelope (`FdoIRaster::GetBounds()`); MapGuide's `RS_Raster::GetExtent()` converts it to
an `RS_Bounds`, and `RS_Raster::GetOriginalWidth()` / `GetOriginalHeight()` give the cell dimensions.

Two conventions bite newcomers:

- **Rows usually start at the top (north)**, as in image files, while MapGuide's geometry is y-up. The
  pipeline sidesteps most of this by treating a raster as a georeferenced image drawn into an extent,
  rather than by addressing individual cells.
- **The extent is an envelope.** A rotated or sheared raster is not represented as a rotated grid in
  this API; it is reduced to its bounding box. Reprojection is handled later, as a warp
  ([§10.6](#106-resolution-resampling-and-overviews)).

### 10.2 Values and data types

Every cell value is a number of some type. FDO distinguishes four families (`FdoRasterDataType`):

| FDO type | Typical use |
|----------|-------------|
| `UnsignedInteger` | class codes, reflectance, 8/16-bit imagery |
| `Integer` | signed measurements |
| `Float` | elevation, temperature, most scientific grids |
| `Double` | high-precision measurements |

MapGuide's `Band::BandDataType` refines this to concrete widths: `UnsignedInt8/16/32/64`,
`Int8/16/32/64`, `Boolean`, `Bit2`, `Bit4`, `Double32`, `Double64`.

The distinction that matters for styling is **continuous vs categorical**:

- A **continuous** band (elevation, temperature) is meaningful when interpolated. Styling usually maps
  ranges of values to colours.
- A **categorical** band (land-use class, a mask) is not meaningful when interpolated. Styling usually
  maps exact values to colours, and resampling must use nearest-neighbour or it invents class codes
  that do not exist.

### 10.3 Bands: the concept to get right

A **band** (also called a **channel**) is one full grid of values over the same extent. A raster with
N bands is N such grids stacked, all the same width and height. FDO treats "band" and "channel" as
synonyms: `FdoIRaster::GetNumberOfBands()` returns the count, and `GetCurrentBand()` /
`SetCurrentBand()` select the one that the other accessors describe (they are 1-based). The bounds,
data model, image size, auxiliary properties and stream all conform to the **current** band.

There are two reasons to have more than one band, and the **data model type** tells you which one you
are looking at:

1. **Colour channels.** An RGB image has three bands (red, green, blue); RGBA has four. Each band is a
   component of one colour per cell. The bands are not independent measurements; together they *are*
   the colour.
2. **Independent measurements.** A scientific or GIS raster can have N bands where each is a separate
   variable — elevation, temperature, salinity, a class code, a quality mask. This is the
   `FdoRasterDataModelType_Data` case, and "band" is the right mental model: N layers of numbers over
   the same grid.

The same shape of data, in two common cases:

```
Three independent data bands (three named measurements over one grid):

              col 0   col 1   col 2
row 0          [ 12]   [ 15]   [ 18]      <- band 1: elevation
               [ 21]   [ 22]   [ 23]      <- band 2: temperature
               [  1]   [  1]   [  2]      <- band 3: land-use class

One RGB image (three colour channels, read as one packed colour per cell):

              col 0          col 1
row 0          R  G  B        R  G  B
             ( 34,139, 34)  (  0,  0,255)
```

So "band" does not by itself mean "colour channel"; it means "one layer of the per-cell value". An
RGB image is the special case where the layers happen to be colour components.

The current MapGuide grid path reads **one band** and cannot select which one. `RasterAdapter` asks
`GridData::ReadRaster` for band `"1"`, but the stream actually comes from `MgRaster::GetStream()` →
`MgFeatureService::GetRaster(handle, xSize, ySize, rasterPropName)`, which takes no band argument; the
code marks multi-band selection as a TODO. The nuance is what that one band contains:

- For **RGB/RGBA**, `GridData::ReadRaster` packs the colour channels into a single 32-bit value, so the
  one band *is* the colour.
- For a **Data model with multiple independent bands**, only the provider's default band (normally band
  1) is read. Grid styles that name other bands (`GridSurfaceStyle::GetBand()`, `GridColorBands`,
  `HillShade::GetBand()`) will not find them on this path.

(`FdoIRaster` exposes `SetCurrentBand`, and `MgRaster` has `SetCurrentBand`, but the feature-service
fetch path used here does not carry the selection through, so the provider's default band is what you
get.)

### 10.4 Colour models and bits per pixel

`FdoRasterDataModelType` names the per-pixel interpretation, and `BitsPerPixel` gives the width. The
common cases:

| Data model | Bits/pixel | Meaning | MapGuide handling |
|------------|-----------|---------|-------------------|
| `Bitonal` | 1 | two colours, foreground/background | fallback decode (`DecodeBitonal`) or grid rules |
| `Palette` | 1, 4, 8 | index into a colour palette | `GetPalette()` + `DecodeMapped` in the fallback |
| `Gray` | 8 (or 16) | monochrome intensity | raw decode or a colour ramp |
| `RGB` | 24 | 8 bits each of R, G, B | `DecodeRGB` fallback |
| `RGBA` | 32 | RGB plus alpha | `DecodeRGBA` fallback |
| `Data` | 1..64 | one or more numeric bands | `GridStylizer` → 32-bit colour band |

For a multi-channel model, `BitsPerPixel` is the total across channels, so RGB at 24 means 8 bits per
channel, not 24 bits per channel.

### 10.5 How the bytes are arranged: interleaving and tiling

Two storage details are invisible in the styled path but essential when reading raw streams:

- **Interleaving** (`FdoRasterDataOrganization`): with `Pixel`, all channels of one cell are adjacent
  (R,G,B,R,G,B…). With `Row`, a whole row of red is followed by a whole row of green, then blue. With
  `Image`, the entire red image is followed by the entire green image, then blue. The same pixel data
  has three completely different byte layouts.
- **Tiling** (`FdoRasterDataModel::GetTileSizeX/Y`): the image may be stored as tiles (64, 128, 256,
  512, 1024 are common). A tile size at or above the image dimensions means "monolithic". A spatial
  query that covers part of a tile may cause the provider to convert to a monolithic image, which the
  FDO documentation warns can have a performance cost.

None of this reaches `GridStylizer`; FDO hands MapGuide a decoded stream for the current band.

### 10.6 Resolution, resampling and overviews

A raster has a **native resolution** (cell size on the ground). The screen has pixels at a different
size. **Resampling** is the process of converting from one grid to another. It happens constantly,
because a map is viewed at many scales:

- **Downsampling** — the output cell covers several input cells (zoomed out). One output value is
  derived from many input values.
- **Upsampling** — the output cell is smaller than the input cell (zoomed in). One input value is
  spread over several output cells, or interpolated between neighbours.

The **resampling filter** decides how:

| Filter | Behaviour | Good for |
|--------|-----------|----------|
| nearest neighbour | pick the closest input cell | categorical data; fast previews |
| bilinear | weighted average of 4 neighbours | continuous data; smooth imagery |
| cubic / bicubic | weighted average of more neighbours | high-quality continuous imagery |
| average / area | average all covered cells | downsampling continuous data without aliasing |

Two kinds of resampling occur in MapGuide:

1. **Provider resampling.** MapGuide sends an FDO `RESAMPLE(rasterProp, minX, minY, maxX, maxY,
   height, width)` to the provider, which returns the image at the requested extent and pixel size
   (see [§6.2](#62-rastergrid-layers-the-fdo-query) and [§11](#11-raster-and-grid-stylization)). The
   provider chooses the filter; the GDAL RFP and WMS providers implement it.
   Separately, setting the image size before reading (`MgRaster::SetImageXSize/YSize`, which
   `RSMgRaster::GetStream` does) gives the provider a chance to use a pre-subsampled copy.
2. **Geometric resampling (warping).** When the layer's coordinate system differs from the map's, the
   raster is not an axis-aligned rectangle in map space. `RasterAdapter` builds a `TransformMesh` and
   the renderer draws the image through it (`DrawScreenRasterTransform`), sampling the source as it
   maps each destination region. This is the reprojection step, and it is also a resampling operation.

**Overviews** (image pyramids) are precomputed lower-resolution copies stored beside the full raster.
They make zoomed-out rendering cheap, because the provider can return a small image without reading
every source cell. FDO's `SetImageXSize` documentation explicitly describes using "a previously
subsampled image where the resolution has been reduced by a factor of 4".

**Resolution vs scale.** Native cell size is a property of the data. What you see is determined by
map scale and DPI: at 1:50,000 and 96 DPI one screen pixel covers about 13 m on the ground, so a 2 m
orthophoto is heavily downsampled while a 30 m DEM is upsampled.

### 10.7 NoData

Real rasters rarely cover their bounding rectangle with valid measurements. A DEM stops at the edge of
its survey; a satellite scene has masked clouds; a land-cover grid may have a "no class" code. Raster
formats record this with a designated **NoData** value, or an alpha channel.

If NoData is treated as an ordinary value it becomes a colour — usually the extreme of the colour ramp,
which paints a black or white collar around every dataset. The pipeline therefore carries NoData
separately:

- FDO: `FdoIRaster::GetNullPixelValue()`.
- MapGuide: `RS_Raster::GetNullValueType()` / `GetNullValueData()`, and `Band::SetNullValue`.
- Styling: `GridSurfaceStyle::GetDefaultColor()` and `GridColorStyle::GetTransparencyColor()` decide
  what a null pixel becomes (often fully transparent).

`GridData::ReadRaster` records a null marker before reading: for an integer `Data` band it uses the
provider's reported null value (`GetNullValueType`/`GetNullValueData`); for a floating-point `Data`
band it uses `FLT_MAX`/`DBL_MAX` (`MG_NODATA_VALUE`); for RGB/RGBA it starts from zero. (The reader
also has a legacy clamp that reclassifies floating-point elevation samples outside ±30000 as null.)

### 10.8 How FDO and MapGuide represent a raster

The same raster passes through four layers of wrapping:

| Concept | FDO | MapGuide server | MapGuide stylization |
|---------|-----|-----------------|----------------------|
| Raster value | `FdoIRaster` | `MgRaster` | `RS_Raster` (`RSMgRaster`) |
| Dimensions | `GetImageXSize/YSize` | `GetImageXSize/YSize` | `GetOriginalWidth/Height` |
| Georeference | `GetBounds()` (FGF envelope) | `GetBounds()` (`MgEnvelope`) | `GetExtent()` (`RS_Bounds`) |
| Bands | `GetNumberOfBands`, `GetCurrentBand`, `SetCurrentBand` | same methods | one `Band` in `GridData` |
| Data model / bits | `GetDataModel()` → type, bpp, organization, tiling, data type | `GetDataModelType`, `GetBitsPerPixel`, `GetDataType` | `GetDataModelType`, `GetBitsPerPixel`, `GetDataType` |
| Palette | via the data model / stream | `GetPalette()` | `GetPalette()` |
| NoData | `GetNullPixelValue()` | `GetNullValueType()/GetNullValue()` | `Band` null value |
| Elevation units | `GetVerticalUnits()` | `GetVerticalUnits()` | `GetVerticalUnits()` |

A raster is still a **feature property**, not a separate kind of object in the query model. A feature
class declares it with an `FdoRasterPropertyDefinition`; `SelectFeatures` with a spatial filter returns
each feature whose raster property intersects the window as an `FdoIRaster`. MapGuide's grid layer
names that property in `GridLayerDefinition::GetGeometry()`, and the same `SelectFeatures` path used for
vector layers returns the raster. `RSMgFeatureReader::GetRaster()` wraps the `MgRaster` in an
`RSMgRaster`, which is the `RS_Raster` the stylizer sees.

That is why the raster pipeline still has an "FDO query" section: it is the same query mechanism, with
a raster-valued property instead of a geometry-valued one.

### 10.9 Vector versus raster, in one table

| | Vector layer | Raster (grid) layer |
|---|--------------|---------------------|
| Unit of data | a feature (geometry + attributes) | a cell value (or a stack of bands) |
| Query result | `FdoIFeatureReader` over features | `FdoIRaster` per feature, resampled |
| Styling decision | per feature, by rule filter | per pixel, by band value/colour rule |
| Draw call | `ProcessPolygon`/`ProcessPolyline`/`ProcessMarker` | `ProcessRaster` |
| Scale handling | scale range selects styles | scale range + `RESAMPLE` size; overviews |
| Typical failure | wrong filter/CS → missing features | wrong band/extent/NoData → black or blank tile |

### 10.10 A worked example: a DEM and an orthophoto

**DEM (single-band continuous).** A GeoTIFF with one `Float` band of elevations, 2000×2000 cells over
4 km × 4 km (2 m cells), NoData = `-9999`. A grid layer's surface style names band `1` and sets a
zero value and scale; its colour style maps elevation ranges to colours.

1. The FDO query returns an `FdoIRaster` for the requested window and pixel size (`RESAMPLE`).
2. `GridData::ReadRaster` reads band `1` into a `Band::Double32` grid and applies the grid's null
   marker (`FLT_MAX` for a floating-point `Data` band; if the provider reports the file's `-9999` as
   its null value, that is honoured instead).
3. `GridStyleSurfaceHandler` applies the surface style; `GridStyleColorHandler` applies the colour
   rules and any hillshade; `GridStyleSurfaceColorHandler` fills null pixels with the default colour.
4. `GridStylizer` writes the result into a 32-bit colour band (NoData included as transparency).
5. `ProcessRaster` blits that colour band into the map framebuffer.

**Orthophoto (three colour bands).** A 24-bit RGB image. There is no meaningful "elevation" or class
value; the layer either maps the three bands to colour channels (`GridColorBands`) or falls back to
decoding the raw RGB stream (`DecodeRGB`) and drawing it as a plain image. That fallback is the
"default MG raster layer style" path in `RasterAdapter`.

The important mental shift: for the DEM, the *value* is the thing being styled; for the orthophoto,
the *bands are already the colour*.

---

## 11. Raster and grid stylization

The raster path is shorter than the vector path but has its own set of rules.

1. The server's `ExecuteRasterQuery` asks the provider for a `RESAMPLE`d raster (see
   [§6.2](#62-rastergrid-layers-the-fdo-query)), so the
   `RS_Raster` the stylizer receives is already approximately the requested pixel size and extent.
2. `DefaultStylizer::StylizeGridLayer` reads each row and calls
   `RasterAdapter::Stylize(renderer, features, ..., raster, gcs, gss, ..., layer2mapxformer)`
   (`Common/Stylization/RasterAdapter.cpp`).
3. `RasterAdapter`:
   - projects the raster extent to the map CS (if a transform exists) and intersects it with the map
     extent; outside that intersection it draws nothing;
   - computes the target pixel width/height and clamps them to the configured
     `MaxRasterImageWidth`/`MaxRasterImageHeight`;
   - if the layer CS differs from the map CS, builds a `TransformMesh` describing the warp;
   - reads the raster into `GridData` at the target size;
   - runs `GridStylizer::ApplyStyles(GridData*, GridSurfaceStyle*, GridColorStyle*)`, which applies the
     colour map/theme and surface/hillshade rules and writes the result into the grid's colour band;
   - calls `renderer->ProcessRaster(colorBand, ..., extent, xformMesh)`.
4. If grid stylization fails (`ApplyStyles` returns false), the adapter falls back to decoding the raw
   raster by bit depth (32/24/8/1 bpp), using the palette or the bitonal rules' foreground/background
   colours, and then calls `ProcessRaster`.
5. `AGGRenderer::ProcessRaster` transforms the centre and device size, then calls `DrawScreenRaster`
   (simple blit) or `DrawScreenRasterTransform` (warped blit through the `TransformMesh`).

Raster is drawn in the layer order like everything else, so a raster layer can be above or below vector
layers; it is not a special background pass.

---

## 12. The backend: `AGGRenderer`

`AGGRenderer` (`Common/Renderers/AGGRenderer.h/.cpp`) is both an `SE_Renderer` and an `RS_FontEngine`.
It is the only rasterizer used by the standard map-image path.

### 12.1 The buffer and the AGG context

- The renderer owns (or borrows) a `width * height` array of 32-bit pixels (`m_rows`). The default
  constructor allocates it; the backbuffer constructor borrows one (used for metatiling and callers
  that already have a framebuffer).
- `agg_context` (`Common/Renderers/agg_context.h`) wraps that buffer in an AGG rendering buffer and
  attaches pixel formats, a scanline rasterizer, renderers, a clip box, and a FreeType font engine.
- The own-buffer constructor clears the buffer to the background colour (premultiplied alpha); the
  backbuffer constructor assumes the caller has already initialized it. Tile renders pass a fully
  transparent background so tiles can be layered client-side.
- Dimensions are clamped to `1..16384` per side.

### 12.2 Drawing primitives

| `Renderer` call (`SE_Renderer` in parentheses) | `AGGRenderer` implementation |
|------------------------------------------------|------------------------------|
| `ProcessPolygon` (simple model) | `DrawScreenPolygon` after point transfer and clipping |
| `ProcessPolyline` (simple model) | `DrawScreenPolyline` |
| `ProcessMarker` (simple model) | `ProcessOneMarker` → render/cache the marker image → `DrawScreenRaster` |
| `ProcessRaster` | `DrawScreenRaster` or `DrawScreenRasterTransform` |
| `ProcessLabelGroup` / `ProcessSELabelGroup` | Queue into `LabelRenderer`/`LabelRendererLocal`; drawn with `DrawScreenText` by `BlastLabels` at `EndMap` |
| `ProcessPoint`/`ProcessLine`/`ProcessArea` (composite) | Inherited from `SE_Renderer`, bottoming out in the `DrawScreen*` methods above |
| `AddDWFContent` | Parse the DWF package and replay its graphics |

`DrawScreenPolygon` transforms the geometry with the supplied `SE_Matrix` and calls AGG's
`render_scanlines_aa_solid`; `DrawScreenPolyline` builds a stroke and does the same. Because the buffer
is shared and each call blends into it, the last draw at a pixel wins — this *is* the compositing
operation.

### 12.3 Clipping

Clipping is controlled by the `requiresClipping` flag passed to the constructor. The `RenderMap` path
uses the caller's `bClip`; tiles pass `false` so features outside the tile can still contribute labels
and symbols that overlap the tile edge. When clipping is on, the adapters and `SE_Renderer` clip
geometry to `GetBounds()`, expanded by a style-dependent offset so a stroke/fill along a clipped edge
does not appear. `AGG` also has a clip box and an alpha-mask clip path used by some drawing operations.

### 12.4 Markers, symbols and images

The simple model's `RS_MarkerDef` can be a built-in shape (square/circle/etc.), a font glyph, or a W2D
symbol from `RS_SymbolManager` (`RSMgSymbolManager` on the server). `AGGRenderer::ProcessOneMarker`
sizes the marker in device space, renders it into an image, and caches the image (`m_imsym`) so repeated
markers are cheap. The composite model does not use `ProcessMarker`; its `SE_Raster` primitives are
resolved through `SE_SymbolManager` and drawn with `DrawScreenRaster`.

---

## 13. The `SE_Renderer` contract: writing a new output backend

The stylizer never writes pixels. It speaks a small, device-independent language of screen-space
polygons, polylines, text and rasters, and a renderer translates that language into the output format.
`AGGRenderer` ([§12](#12-the-backend-aggrenderer)) is the image backend; `DWFRenderer` writes W2D/DWF,
`KmlRenderer` writes KML,
`UTFGridRenderer` writes a JSON hit-test grid, and `FeatureInfoRenderer` writes nothing at all — it uses
the same callbacks to collect feature information. Adding a new format is a matter of implementing the
same contract.

### 13.1 The contract has two halves

`SE_Renderer` sits on top of `Renderer`, and the two classes divide the work:

| Layer | Methods | Who implements |
|-------|---------|----------------|
| World-space primitives (`Renderer`) | `ProcessPolygon`, `ProcessPolyline`, `ProcessRaster`, `ProcessMarker`, `ProcessLabelGroup` | You (simple style model) |
| Screen-space primitives (`SE_Renderer`) | `DrawScreenPolygon`, `DrawScreenPolyline`, `DrawScreenRaster` (×2), `DrawScreenText` | You |
| Composite layout (`SE_Renderer`) | `ProcessPoint`, `ProcessLine`, `ProcessArea`, `DrawSymbol` | Inherited |
| Lifecycle | `StartMap`/`EndMap`, `StartLayer`/`EndLayer`, `StartFeature`/`EndFeature` | You (`EndFeature` is optional) |
| Context | `GetMapInfo`, `GetBounds`, `GetMapScale`, `GetDpi`, `GetMetersPerUnit`, `GetDrawingScale`, ... | You |
| Units and transforms | `YPointsUp`, `GetWorldToScreenTransform`, `WorldToScreenPoint`, `ScreenToWorldPoint`, `GetScreenUnitsPer*` | You |
| Labels | `ProcessLabelGroup` (simple), `ProcessSELabelGroup` (composite), `AddExclusionRegion` | You or stub |
| Capabilities | `RequiresClipping`, `RequiresLabelClipping`, `SupportsZ`, `SupportsTooltips`, `SupportsHyperlinks`, `RequiresCompositeLineStyleSeparation`, ... | Override as needed; `SE_Renderer` has defaults |

There are three ways to satisfy it, and the right one depends on the output:

- **Screen-space backend** (`AGGRenderer`, `DWFRenderer`). Implement `DrawScreen*` and the
  transform/unit methods. Simple `Process*` calls route the geometry to `DrawScreen*`; composite
  styles are handled for you by `SE_Renderer::ProcessPoint/Line/Area` → `DrawSymbol` → `DrawScreen*`.
  This is the gist's model and the right starting point for a raster or canvas-like vector format
  (SVG, PDF, a GDI/Qt surface, a plotting API).
- **World-space scene backend** (`KmlRenderer`). Implement `Process*` to emit your format's own
  constructs (placemarks, folders, JSON records) and leave `DrawScreen*` as stubs. For composite
  styles, also override `ProcessPoint`/`ProcessLine`/`ProcessArea`, because the base implementations go
  through `DrawSymbol` and therefore through `DrawScreen*`; KML's overrides translate the
  `SE_Render*Style` back into its simple `ProcessMarker`/`ProcessPolyline`/`ProcessPolygon` calls.
- **Collector backend** (`FeatureInfoRenderer`, `UTFGridRenderer`). Override the lifecycle and
  `Process*` callbacks to record ids, properties or hit-test results; drawing methods are stubs or
  coarse rasterizers.

### 13.2 What you get, and what you must write

`SE_Renderer` already implements the following, so do not reimplement them:

- `GetRasterGridSize`/`SetRasterGridSize`, `GetMinRasterGridSize`/`SetMinRasterGridSize`,
  `GetRasterGridSizeOverrideRatio`/`SetRasterGridSizeOverrideRatio`,
  `GetMaxRasterImageWidth`/`GetMaxRasterImageHeight` and their setters.
- `SupportsTooltips()` (default `true`), `SupportsHyperlinks()` (default `true`),
  `RequiresCompositeLineStyleSeparation()` (default `true`), `GetBufferPool`/`SetBufferPool`.
- `ProcessPoint`, `ProcessLine`, `ProcessArea`, `DrawSymbol`, `AddLabel`, `ProcessLineLabels`,
  `CloneRenderStyle`, `GetLastSymbolExtent`, `SetRenderSelectionMode`.
- `GetWorldToScreenRotation()` (returns 0), `OptimizeGeometry()` (returns `true`),
  `GetDesiredPolygonOrientation()` (returns `NotApplicable`).

`EndFeature()` also has an empty default; override it only if your format groups a feature's output
(KML closes a `<Placemark>` there).

The pure virtuals you must supply:

- Lifecycle and context: `StartMap`, `EndMap`, `StartLayer`, `EndLayer`, `StartFeature`,
  `GetMapInfo`, `GetLayerInfo`, `GetFeatureClassInfo`, `GetMapScale`, `GetDrawingScale`,
  `GetMetersPerUnit`, `GetDpi`, `GetBounds`.
- Simple primitives: `ProcessPolygon`, `ProcessPolyline`, `ProcessRaster`, `ProcessMarker`,
  `ProcessLabelGroup`.
- Screen primitives: `DrawScreenPolygon`, `DrawScreenPolyline`, both `DrawScreenRaster` overloads,
  `DrawScreenText`.
- Transforms/units: `YPointsUp`, `GetWorldToScreenTransform`, `WorldToScreenPoint`,
  `ScreenToWorldPoint`, `GetScreenUnitsPerMillimeterDevice`, `GetScreenUnitsPerMillimeterWorld`,
  `GetScreenUnitsPerPixel`.
- Labels and capabilities: `ProcessSELabelGroup`, `AddExclusionRegion`, `RequiresClipping`,
  `RequiresLabelClipping`, `SupportsZ`.
- Optional: `AddDWFContent`, `SetSymbolManager` (stub them if you do not support drawing layers or
  legacy W2D symbols).

### 13.3 Coordinates, units and the transform

This is the part that most often produces a blank or mirrored output. The contract is:

- `StartMap` gives you the **map extent** (MCS), map scale, DPI and meters-per-unit. Store them and
  return them from `GetBounds`, `GetMapScale`, `GetDpi`, `GetMetersPerUnit`.
- Compute `m_drawingScale = mapScale * (0.0254 / dpi) / metersPerUnit` and return it from
  `GetDrawingScale`. It is **MCS units per pixel**; the stylizer uses it for arc tessellation and
  screen-size conversion.
- Build the world→screen transform and its inverse. `WorldToScreenPoint`/`ScreenToWorldPoint` and
  `GetWorldToScreenTransform` must agree with it.
- `DrawScreen*` receive a `LineBuffer` and an `SE_Matrix`; **apply the matrix to the geometry**
  before emitting. The matrix is not always the map transform: the simple-style path passes the
  world→screen transform (as `AGGRenderer::ProcessPolygon` does), while the composite path passes a
  symbol-local screen-space transform. The safe rule is to use the matrix supplied with each call,
  never a transform you cached yourself.
- `YPointsUp` must match the transform you built. If your output's y axis points down, return
  `false`; the stylizer pre-inverts symbol geometry so authored symbols still look right. The
  skeleton below builds a y-up transform and returns `true`; a top-down surface should either build
  the y-down transform and return `false`, or flip when it writes and keep the y-up transform (which
  is what `AGGRenderer` does with its AGG buffer).
- The unit accessors describe the screen unit. For a pixel canvas:
  `GetScreenUnitsPerMillimeterDevice = dpi / MILLIMETERS_PER_INCH`,
  `GetScreenUnitsPerMillimeterWorld = dpi / MILLIMETERS_PER_INCH / mapScale`,
  `GetScreenUnitsPerPixel = 1`. For a vector format whose user unit is not a pixel, choose a
  consistent mapping and keep all three accessors consistent with it.

If you return `GetRSFontEngine() == NULL`, text is not measured through your renderer; `DrawScreenText`
will still be called for simple labels if you implement it, but the composite text path expects a font
engine for metrics. A label-capable backend usually either derives from `RS_FontEngine` (as
`AGGRenderer` and `DWFRenderer` do) or implements its own text layout and stubs the draw path.

### 13.4 Capability flags

| Virtual | Default | What it changes |
|---------|---------|-----------------|
| `RequiresClipping()` | pure | If true, the stylizer clips geometry to the viewport before calling you. Return false only if you clip yourself or can accept out-of-bounds geometry (KML returns false). |
| `RequiresLabelClipping()` | pure | As above, for label geometry when `RequiresClipping` is false. |
| `SupportsZ()` | pure | If false, the stylizer strips Z and does not expect 3D output. If true, Z is preserved for elevation-aware backends. |
| `SupportsTooltips()` | `true` | If false, the stylizer does not evaluate tooltip expressions, so `StartFeature` receives no tooltip. |
| `SupportsHyperlinks()` | `true` | Same for the URL/hyperlink expression. |
| `RequiresCompositeLineStyleSeparation()` | `true` | If true, a simple line rule with several strokes is rendered in one pass per stroke (re-querying the feature each time). A scene backend that can hold all strokes in one object should return false, or it gets one object per pass (KML does this: ticket #2488). |
| `OptimizeGeometry()` | `true` | Enables simplification of tiny text/geometry. Turn it off for exact vector export. |
| `GetDesiredPolygonOrientation()` | `NotApplicable` | Return `Clockwise`/`CounterClockwise` if your format requires a winding; the server reorients polygons while reading AGF. |
| `GetWorldToScreenRotation()` | `0` | Override for a rotated viewport. |

### 13.5 Lifecycle and output flushing

The call order is stable:

```
StartMap(...)
  for each layer:
    StartLayer(...)
      for each feature:
        StartFeature(feature, initialPass, tooltip, url, theme, ...)
          ProcessPolygon / ProcessPolyline / ProcessMarker / ProcessRaster / ProcessLabelGroup
          (and for composite styles: ProcessPoint / ProcessLine / ProcessArea)
        EndFeature()          // after the feature's last style pass
    EndLayer()
  RenderSelection(...)        // before EndMap, if there is a selection
  RenderWatermarks(...)       // before EndMap
EndMap()
```

Two consequences:

- `StartFeature` is called **once per style pass** of a feature; `initialPass` is true only for the
  first pass, and `EndFeature` fires once, after the last. A scene backend should open its
  per-feature container on the initial pass (or when none is open) and close it in `EndFeature`.
  KML's comment on this is the clearest explanation in the tree.
- `EndMap` is where deferred work happens: `AGGRenderer` blasts labels there, and a document
  backend closes its document/streams there. If your output is a file or a byte array, that is the
  point at which it must be complete. Selection and watermarks are drawn before `EndMap`, so they
  are part of the same output.

Labels are a special case: if you do not implement `ProcessLabelGroup`/`ProcessSELabelGroup` (and
`DrawScreenText`), your output has no labels. If you do, you are responsible for overposting and
exclusion regions, or you can reuse `LabelRenderer`/`LabelRendererLocal` as `AGGRenderer` does. A
scene backend like KML often maps the label text onto its own feature metadata instead of drawing it.

### 13.6 A skeleton backend

The gist at
`https://gist.github.com/jumpinjackie/69c54ad0174bd7c0c22becae78da6e27` is a screen-space starting
point. Below is the same skeleton, lightly corrected so it compiles and is internally consistent: the
published file initializes a non-existent `m_activeLayer`, its `StartMap` omits `m_mapInfo = mapInfo`
(so `GetMapInfo()` would return null and map-context expressions would evaluate empty), and its
`YPointsUp()` returns `false` while the transform it builds is y-up. It also leaves a fixed-surface
block commented out; here it is enabled because that is the common case for an image-like backend.
Delete those members and the transform block for a world-space backend.

Header:

```cpp
#ifndef _MYRENDERER_H_
#define _MYRENDERER_H_

#include "Renderers.h"
#include "SE_Renderer.h"

class MyRenderer : public SE_Renderer
{
public:
    RENDERERS_API MyRenderer();
    RENDERERS_API virtual ~MyRenderer();

    // Lifecycle
    RENDERERS_API virtual void StartMap(RS_MapUIInfo* mapInfo, RS_Bounds& extents,
                                       double mapScale, double dpi, double metersPerUnit,
                                       CSysTransformer* xformToLL);
    RENDERERS_API virtual void EndMap();
    RENDERERS_API virtual void StartLayer(RS_LayerUIInfo* layerInfo, RS_FeatureClassInfo* classInfo);
    RENDERERS_API virtual void EndLayer();
    RENDERERS_API virtual void StartFeature(RS_FeatureReader* feature, bool initialPass,
                                           const RS_String* tooltip = NULL, const RS_String* url = NULL,
                                           const RS_String* theme = NULL, double zOffset = 0.0,
                                           double zExtrusion = 0.0,
                                           RS_ElevationType zOffsetType = RS_ElevationType_RelativeToGround);

    // World-space (simple style model)
    RENDERERS_API virtual void ProcessPolygon(LineBuffer* lb, RS_FillStyle& fill);
    RENDERERS_API virtual void ProcessPolyline(LineBuffer* lb, RS_LineStroke& lsym);
    RENDERERS_API virtual void ProcessRaster(unsigned char* data, int length, RS_ImageFormat format,
                                            int width, int height, RS_Bounds& extents,
                                            TransformMesh* xformMesh = NULL);
    RENDERERS_API virtual void ProcessMarker(LineBuffer* lb, RS_MarkerDef& mdef, bool allowOverpost,
                                            RS_Bounds* bounds = NULL);
    RENDERERS_API virtual void ProcessLabelGroup(RS_LabelInfo* labels, int nlabels,
                                                const RS_String& text, RS_OverpostType type,
                                                bool exclude, LineBuffer* path, double scaleLimit);

    // Drawing layers and legacy symbols (stub if unsupported)
    RENDERERS_API virtual void AddDWFContent(RS_InputStream* in, CSysTransformer* xformer,
                                            const RS_String& section, const RS_String& passwd,
                                            const RS_String& w2dfilter);
    RENDERERS_API virtual void SetSymbolManager(RS_SymbolManager* manager);

    // Context
    RENDERERS_API virtual RS_MapUIInfo* GetMapInfo();
    RENDERERS_API virtual RS_LayerUIInfo* GetLayerInfo();
    RENDERERS_API virtual RS_FeatureClassInfo* GetFeatureClassInfo();
    RENDERERS_API virtual double GetMapScale();
    RENDERERS_API virtual double GetDrawingScale();
    RENDERERS_API virtual double GetMetersPerUnit();
    RENDERERS_API virtual double GetDpi();
    RENDERERS_API virtual RS_Bounds& GetBounds();

    // Capabilities
    RENDERERS_API virtual bool RequiresClipping();
    RENDERERS_API virtual bool RequiresLabelClipping();
    RENDERERS_API virtual bool SupportsZ();

    // Screen-space (composite style model)
    RENDERERS_API virtual void DrawScreenPolyline(LineBuffer* polyline, const SE_Matrix* xform,
                                                 const SE_LineStroke& lineStroke);
    RENDERERS_API virtual void DrawScreenPolygon(LineBuffer* polygon, const SE_Matrix* xform,
                                                unsigned int fill);
    RENDERERS_API virtual void DrawScreenRaster(unsigned char* data, int length, RS_ImageFormat format,
                                               int native_width, int native_height, double x, double y,
                                               double w, double h, double angleDeg);
    RENDERERS_API virtual void DrawScreenRaster(unsigned char* data, int length, RS_ImageFormat format,
                                               int native_width, int native_height, double x, double y,
                                               double w, double h, double angleDeg, double alpha);
    RENDERERS_API virtual void DrawScreenText(const RS_TextMetrics& tm, RS_TextDef& tdef,
                                             double insx, double insy, RS_F_Point* path, int npts,
                                             double param_position);

    // Transforms and units
    RENDERERS_API virtual bool YPointsUp();
    RENDERERS_API virtual void GetWorldToScreenTransform(SE_Matrix& xform);
    RENDERERS_API virtual void WorldToScreenPoint(double& inx, double& iny, double& ox, double& oy);
    RENDERERS_API virtual void ScreenToWorldPoint(double& inx, double& iny, double& ox, double& oy);
    RENDERERS_API virtual double GetScreenUnitsPerMillimeterDevice();
    RENDERERS_API virtual double GetScreenUnitsPerMillimeterWorld();
    RENDERERS_API virtual double GetScreenUnitsPerPixel();

    // Labels
    RENDERERS_API virtual RS_FontEngine* GetRSFontEngine();
    RENDERERS_API virtual void ProcessSELabelGroup(SE_LabelInfo* labels, int nlabels,
                                                   RS_OverpostType type, bool exclude,
                                                   LineBuffer* path = NULL);
    RENDERERS_API virtual void AddExclusionRegion(RS_F_Point* fpts, int npts);

private:
    RS_MapUIInfo* m_mapInfo;
    RS_LayerUIInfo* m_layerInfo;
    RS_FeatureClassInfo* m_fcInfo;

    // Fixed-size surface state. Omit these and the transform methods for a
    // world-space backend.
    SE_Matrix m_xform;
    SE_Matrix m_ixform;
    int m_width;
    int m_height;

    RS_Bounds m_extents;
    double m_drawingScale;
    double m_metersPerUnit;
    double m_dpi;
    double m_mapScale;
};

#endif
```

The core of the implementation (the trivial context getters are one-line returns):

```cpp
#include "MyRenderer.h"

MyRenderer::MyRenderer()
    : m_mapInfo(NULL), m_layerInfo(NULL), m_fcInfo(NULL),
      m_width(0), m_height(0),
      m_drawingScale(0.0), m_metersPerUnit(1.0), m_dpi(96.0), m_mapScale(0.0)
{
}

MyRenderer::~MyRenderer()
{
    // release / flush any format-specific state
}

void MyRenderer::StartMap(RS_MapUIInfo* mapInfo, RS_Bounds& extents,
                          double mapScale, double dpi, double metersPerUnit,
                          CSysTransformer* /*xformToLL*/)
{
    m_mapInfo       = mapInfo;          // the gist omits this
    m_mapScale      = mapScale;
    m_dpi           = dpi;
    m_metersPerUnit = metersPerUnit;
    m_extents       = extents;

    // For a fixed-size surface, m_width/m_height must already be set.
    double arDisplay = (double)m_width / (double)m_height;
    double arMap     = m_extents.width() / m_extents.height();

    double scale = (arDisplay > arMap)
        ? (double)m_height / m_extents.height()
        : (double)m_width  / m_extents.width();

    m_xform.x0 = scale;  m_xform.x1 = 0.0;   m_xform.x2 = -scale * m_extents.minx;
    m_xform.y0 = 0.0;    m_xform.y1 = scale; m_xform.y2 = -scale * m_extents.miny;

    m_ixform.x0 = 1.0 / scale; m_ixform.x1 = 0.0;          m_ixform.x2 = m_extents.minx;
    m_ixform.y0 = 0.0;         m_ixform.y1 = m_ixform.x0; m_ixform.y2 = m_extents.miny;

    double metersPerPixel = METERS_PER_INCH / m_dpi;
    m_drawingScale = m_mapScale * metersPerPixel / m_metersPerUnit;

    // TODO: initialise your document/output here
}

void MyRenderer::EndMap()
{
    // TODO: flush/close your document here
    m_mapInfo = NULL;
}

void MyRenderer::StartLayer(RS_LayerUIInfo* layerInfo, RS_FeatureClassInfo* classInfo)
{
    m_layerInfo = layerInfo;
    m_fcInfo    = classInfo;
    // TODO: open a layer/group in your output
}

void MyRenderer::EndLayer()
{
    // TODO: close the layer/group
    m_layerInfo = NULL;
    m_fcInfo    = NULL;
}

void MyRenderer::StartFeature(RS_FeatureReader* /*feature*/, bool /*initialPass*/,
                              const RS_String* /*tooltip*/, const RS_String* /*url*/,
                              const RS_String* /*theme*/, double /*zOffset*/,
                              double /*zExtrusion*/, RS_ElevationType /*zOffsetType*/)
{
    // TODO: open a feature record, or record tooltip/url/theme
}

void MyRenderer::ProcessPolygon(LineBuffer* lb, RS_FillStyle& fill)
{
    // Route to the screen half, or emit a polygon directly. A real backend must
    // also handle fill patterns and convert the outline width to screen units;
    // AGGRenderer::ProcessPolygon is the worked example.
    if (fill.color().alpha() != 0)
        DrawScreenPolygon(lb, &m_xform, fill.color().argb());
    if (fill.outline().color().alpha() != 0)
        DrawScreenPolyline(lb, &m_xform, fill.outline());
}

void MyRenderer::ProcessPolyline(LineBuffer* lb, RS_LineStroke& lsym)
{
    DrawScreenPolyline(lb, &m_xform, lsym);
}

void MyRenderer::ProcessMarker(LineBuffer* /*lb*/, RS_MarkerDef& /*mdef*/,
                               bool /*allowOverpost*/, RS_Bounds* /*bounds*/)
{
    // A marker is usually decomposed into DrawScreenText / DrawScreenPolygon /
    // DrawScreenPolyline / DrawScreenRaster calls; see AGGRenderer::ProcessOneMarker.
}

void MyRenderer::ProcessRaster(unsigned char* /*data*/, int /*length*/,
                               RS_ImageFormat /*format*/, int /*width*/, int /*height*/,
                               RS_Bounds& /*extents*/, TransformMesh* /*xformMesh*/)
{
    // Leave empty if your format has no raster concept.
}

void MyRenderer::ProcessLabelGroup(RS_LabelInfo* /*labels*/, int /*nlabels*/,
                                   const RS_String& /*text*/, RS_OverpostType /*type*/,
                                   bool /*exclude*/, LineBuffer* /*path*/, double /*scaleLimit*/)
{
    // Forward to a LabelRenderer, or record the text in your format.
}

void MyRenderer::DrawScreenPolyline(LineBuffer* /*polyline*/, const SE_Matrix* /*xform*/,
                                    const SE_LineStroke& /*lineStroke*/)
{
    // TODO: emit a polyline in your format
}

void MyRenderer::DrawScreenPolygon(LineBuffer* /*polygon*/, const SE_Matrix* /*xform*/,
                                   unsigned int /*fill*/)
{
    // TODO: emit a filled polygon in your format
}

void MyRenderer::DrawScreenRaster(unsigned char* /*data*/, int /*length*/,
                                  RS_ImageFormat /*format*/, int /*native_width*/,
                                  int /*native_height*/, double /*x*/, double /*y*/,
                                  double /*w*/, double /*h*/, double /*angleDeg*/)
{
}

void MyRenderer::DrawScreenRaster(unsigned char* /*data*/, int /*length*/,
                                  RS_ImageFormat /*format*/, int /*native_width*/,
                                  int /*native_height*/, double /*x*/, double /*y*/,
                                  double /*w*/, double /*h*/, double /*angleDeg*/,
                                  double /*alpha*/)
{
}

void MyRenderer::DrawScreenText(const RS_TextMetrics& /*tm*/, RS_TextDef& /*tdef*/,
                                double /*insx*/, double /*insy*/, RS_F_Point* /*path*/,
                                int /*npts*/, double /*param_position*/)
{
    // TODO: emit text, or leave empty if GetRSFontEngine() returns NULL
}

bool MyRenderer::YPointsUp()
{
    // The transform above is y-up (world miny -> screen 0). If your surface is
    // top-down, build the y-down transform instead and return false.
    return true;
}

void MyRenderer::GetWorldToScreenTransform(SE_Matrix& xform) { xform = m_xform; }

void MyRenderer::WorldToScreenPoint(double& inx, double& iny, double& ox, double& oy)
{
    m_xform.transform(inx, iny, ox, oy);
}

void MyRenderer::ScreenToWorldPoint(double& inx, double& iny, double& ox, double& oy)
{
    m_ixform.transform(inx, iny, ox, oy);
}

double MyRenderer::GetScreenUnitsPerMillimeterDevice()
{
    return m_dpi / MILLIMETERS_PER_INCH;
}

double MyRenderer::GetScreenUnitsPerMillimeterWorld()
{
    return m_dpi / MILLIMETERS_PER_INCH / m_mapScale;
}

double MyRenderer::GetScreenUnitsPerPixel() { return 1.0; }

RS_FontEngine* MyRenderer::GetRSFontEngine() { return NULL; }

void MyRenderer::ProcessSELabelGroup(SE_LabelInfo* /*labels*/, int /*nlabels*/,
                                     RS_OverpostType /*type*/, bool /*exclude*/,
                                     LineBuffer* /*path*/)
{
}

void MyRenderer::AddExclusionRegion(RS_F_Point* /*fpts*/, int /*npts*/) {}

void MyRenderer::AddDWFContent(RS_InputStream* /*in*/, CSysTransformer* /*xformer*/,
                               const RS_String& /*section*/, const RS_String& /*passwd*/,
                               const RS_String& /*w2dfilter*/)
{
}

void MyRenderer::SetSymbolManager(RS_SymbolManager* /*manager*/) {}

bool MyRenderer::RequiresClipping()      { return false; }
bool MyRenderer::RequiresLabelClipping() { return false; }
bool MyRenderer::SupportsZ()             { return false; }

// Trivial context getters:
RS_MapUIInfo*        MyRenderer::GetMapInfo()          { return m_mapInfo; }
RS_LayerUIInfo*      MyRenderer::GetLayerInfo()        { return m_layerInfo; }
RS_FeatureClassInfo* MyRenderer::GetFeatureClassInfo() { return m_fcInfo; }
double               MyRenderer::GetMapScale()         { return m_mapScale; }
double               MyRenderer::GetDrawingScale()     { return m_drawingScale; }
double               MyRenderer::GetMetersPerUnit()    { return m_metersPerUnit; }
double               MyRenderer::GetDpi()              { return m_dpi; }
RS_Bounds&           MyRenderer::GetBounds()           { return m_extents; }
```

What to fill in before it is useful:

- Set `m_width`/`m_height` from your output surface (constructor or a setter) before `StartMap`, or
  delete them and the transform block if your backend works in world space.
- Implement `DrawScreenPolygon`/`DrawScreenPolyline`/`DrawScreenRaster`/`DrawScreenText`; that is
  where your format's primitives are emitted.
- `ProcessMarker` and `ProcessRaster` are the other two real entry points. Marker rendering is
  usually a decomposition into the four `DrawScreen*` calls; if your format has no raster, leave the
  raster methods empty.
- Override `EndFeature` if a feature is one object in your output (KML does this).
- Override `SupportsTooltips`/`SupportsHyperlinks` to return `false` if you do not carry them, and
  `RequiresCompositeLineStyleSeparation` to return `false` if you can draw several line strokes in
  one object.
- If you need labels, implement `ProcessLabelGroup`/`ProcessSELabelGroup`/`DrawScreenText` and
  either reuse `LabelRenderer` or provide an `RS_FontEngine`.

### 13.7 Wiring a new renderer into the service

The standard map-image path is `AGGRenderer`-specific at the top even though the middle is not:

| Layer | Type | Note |
|-------|------|------|
| `MgServerRenderingService::CreateRenderer` | returns `AGGRenderer*` | constructs the AGG backend |
| `RenderMapInternal` | takes `AGGRenderer* dr` | top-level map path |
| `CreateImageFromRenderer` / `AGGRenderer::Save` | `AGGRenderer` | encodes the framebuffer |
| `RenderLayers`, `RenderSelection`, `RenderWatermarks` | take `Renderer*` | already backend-neutral |
| `DefaultStylizer`, `StylizationEngine` | take `Renderer*` / `SE_Renderer*` | already backend-neutral |

There are two practical ways to connect a new backend:

1. **Generalize the map-image path.** Change `RenderMapInternal`'s `AGGRenderer*` parameter to
   `SE_Renderer*` (or `Renderer*`), and replace the final `CreateImageFromRenderer`/`dr->Save` with a
   format-specific finalize step. This is the invasive option: `RenderMapInternal` is shared by
   `RenderMap`, tiles, dynamic overlays and metatiles, and `CreateImageFromRenderer` is AGG-only.
2. **Add a new operation.** `RenderTileUTFGrid` is the in-tree precedent: it deliberately does not
   call `RenderMapInternal` because that path "is biased towards image-based SE_Renderers", and
   instead inlines `StartMap` → `RenderLayers` → `EndMap`, then reads the renderer's own output. This
   is the cheapest route for a new format and needs no change to the existing image path. Add the
   operation id/version in `Common/MapGuideCommon/Services/RenderingDefs.h`, the handler in
   `Server/src/Services/Rendering/RenderingOperationFactory.cpp`, and a web/OpenAPI entry if it is
   exposed over HTTP.

Where the class lives depends on who uses it:

- A **shared output backend** belongs in `Common/Renderers` and exports with `RENDERERS_API`
  (`AGGRenderer`, `DWFRenderer`, `KmlRenderer`, `UTFGridRenderer` are there).
- A **server-only collector** belongs in `Server/src/Services/Rendering` and exports with
  `MG_SERVER_RENDERING_API` (`FeatureInfoRenderer` is there).

Add the translation unit to the relevant `CMakeLists.txt`; on Windows, also add it to the
`.vcxproj`/`.vcxproj.filters` (and `Renderers.rc` if you add resources).

### 13.8 In-tree backends as models

| Renderer | Base | Strategy | Output | What it demonstrates |
|----------|------|----------|--------|----------------------|
| `AGGRenderer` | `SE_Renderer`, `RS_FontEngine` | screen-space | PNG/JPEG/GIF/TIFF, or raw framebuffer | the reference image backend; AGG context; `LabelRenderer` |
| `DWFRenderer` | `SE_Renderer`, `RS_FontEngine` | screen-space | W2D / DWF | a vector output backend; W2D writer |
| `EPlotRenderer` | `DWFRenderer` | screen-space | EPlot DWF | extending an existing backend with plot resources |
| `KmlRenderer` | `SE_Renderer` | world-space scene | KML | `Process*` build placemarks; `ProcessPoint/Line/Area` bridge composite styles; `DrawScreen*` stubs; `EndFeature` closes a placemark; `RequiresCompositeLineStyleSeparation=false` |
| `UTFGridRenderer` | `SE_Renderer` | collector / id rasterizer | JSON grid | `StartFeature` records the current feature id; `Process*` rasterize ids into a coarse grid; `EndMap` encodes the grid |
| `FeatureInfoRenderer` | `SE_Renderer`, `RS_FontEngine` | collector | no graphics | brute-force hit-testing / property collection over rendered geometry; delegates drawing to an optional renderer |
| `FeaturePropRenderer` | `FeatureInfoRenderer` | collector | property bag | per-feature property extraction using the same callbacks |

KML is the most instructive contrast to AGG: it ignores the screen-space half entirely, builds KML
from world coordinates in `ProcessPolygon`/`ProcessPolyline`/`ProcessMarker`, and overrides
`ProcessPoint`/`ProcessLine`/`ProcessArea` because the inherited composite implementations would
otherwise go through `DrawSymbol` and the stubbed `DrawScreen*` methods.

### 13.9 Checklist and pitfalls

Checklist for a new backend:

1. Decide the strategy: screen-space canvas, world-space scene, or collector.
2. Implement the pure virtuals listed in [§13.2](#132-what-you-get-and-what-you-must-write); leave
   `EndFeature` alone unless you group per feature.
3. In `StartMap`, store the map info (including `m_mapInfo`), extent, scale, DPI and meters-per-unit.
4. Build the world→screen transform and the unit accessors; make `YPointsUp` agree with them.
5. Set the capability flags deliberately ([§13.4](#134-capability-flags)).
6. Decide whether labels are supported; stub them cleanly if not.
7. Flush or close the output in `EndMap`.
8. Export and build it (`RENDERERS_API`/`MG_SERVER_RENDERING_API`, CMake, and the Windows project).
9. Wire an operation or entry point ([§13.7](#137-wiring-a-new-renderer-into-the-service)).
10. Validate against a simple map: known extent, coordinate system, units, a selection, and at least
    one composite style.

Pitfalls, in the order they usually appear:

- **Forgetting `m_mapInfo = mapInfo` in `StartMap`.** `GetMapInfo()` then returns null and
  `MAPNAME`, `SESSION`, `MAPSCALE` and the other map-context expressions evaluate empty.
- **Ignoring the `SE_Matrix` passed to `DrawScreen*`, or applying a cached transform instead.** The
  same method is called with different matrices by the simple and composite paths
  ([§13.3](#133-coordinates-units-and-the-transform)).
- **`YPointsUp` disagreeing with the transform.** The output is mirrored or upside-down; symbol
  geometry is pre-inverted based on this flag.
- **Not setting `GetDrawingScale`.** Arc tessellation and any screen-size conversion are wrong,
  typically producing coarse curves or wrong line weights.
- **Returning `SupportsZ() == true` while dropping Z.** The stylizer preserves Z for you, and the
  output silently loses elevation information.
- **Returning `RequiresClipping() == false` without clipping.** Out-of-bounds geometry reaches your
  backend; for a fixed canvas this can mean huge coordinate values and wasted work.
- **Leaving `RequiresCompositeLineStyleSeparation()` at its default `true` for a scene format.** A
  simple line rule with several strokes re-renders the feature once per stroke, producing duplicate
  objects (KML ticket #2488 is the worked example of fixing this).
- **Stubbing the label methods and expecting labels.** Labels are deferred and only appear if your
  renderer implements the label entry points; `GetRSFontEngine() == NULL` also means composite text
  has no metrics.
- **Forgetting selection mode in the simple path.** `SE_Renderer` handles selection for composite
  styles, but the simple `Process*` methods are yours: check `m_bSelectionMode` (it is protected) or
  override `SetRenderSelectionMode`, and substitute your selection style, or selections will render
  with their normal styling.
- **Forgetting to finalize in `EndMap`.** A document/stream backend that does not close there
  produces truncated output.
- **Opening a per-feature container on every style pass.** `StartFeature` is called once per pass;
  use `initialPass` and close in `EndFeature`, or you get one object per pass.
- **Sharing mutable renderer state across requests.** A renderer instance is per render; keep it
  local to the request.

---

## 14. Labels and overposting

Labels are the one part of the pipeline that is not immediate. They are collected during layer
stylization and drawn at `EndMap`, after all geometry, selection and watermarks. This is deliberate: a
label must be positioned and collision-tested against the whole map, not just the feature that produced
it.

1. An adapter/engine calls `renderer->ProcessLabelGroup(...)` (simple) or
   `ProcessSELabelGroup(...)` (composite) with one or more candidate positions, the text or render
   style, an overpost type (`AllFit`, `FirstFit`, `All`), an "exclude" flag, an optional path for
   curved labels, and a scale limit.
2. `AGGRenderer`'s label manager (`LabelRenderer`, or `LabelRendererLocal` for tiles) stores the label,
   computes its on-screen rotated bounds, and adds any exclusion regions.
3. At `EndMap`, `BlastLabels` (`Common/Stylization/LabelRenderer.cpp` for the global manager,
   `LabelRendererLocal.cpp` for tiles):
   - stitches pieces of curved labels;
   - computes bounds and repeats positions along paths;
   - sorts groups into tile buckets (for the local/tiled variant) so only labels visible to a tile are
     drawn there;
   - applies rejection and overposting: `SimpleOverpost` keeps a list of accepted rectangles and tests
     candidates for overlap;
   - draws the surviving labels with `DrawScreenText`.

Choosing between the two label managers is a constructor flag (`localOverposting`):

- `RenderMap`/`RenderDynamicOverlay` → `false` → `LabelRenderer` (global overposting over the whole
  image);
- tile rendering → `true` → `LabelRendererLocal` with a `tileExtentOffset`, which makes label placement
  consistent across tile boundaries and lets a label that overlaps a boundary appear in the
  neighbouring tile.

Scale limits (`TextSymbol::GetScaleLimit`) suppress labels outside a scale band. A missing label is
usually one of: a failing rule filter, an empty/expression text, a scale limit, an overpost rejection,
or a feature whose centroid is off-screen.

---

## 15. Selection and watermarks

### 15.1 Selection

`RenderSelection` (`ServerRenderingService.cpp`) runs after `RenderLayers` and before `EndMap`:

1. It sets `SetRenderSelectionMode(true)` (optionally with an explicit colour), which makes the
   renderer substitute the selection fill/stroke/marker/text colours.
2. It builds a `modLayers` collection where each selected layer is repeated with an override filter
   generated by `MgSelection::GenerateFilters(layer, className, m_renderSelectionBatchSize)`. The batch
   size comes from `RenderingServiceProperties/RenderSelectionBatchSize`.
3. It calls `MgMappingUtil::StylizeLayers` again with the generated override filters. Because the
   override filters select the chosen features by id, only those features are fetched, and the renderer
   paints them with the selection style on top of the normal map.
4. It resets selection mode so subsequent watermarks/labels are normal.

Selection labels are queued in the same label manager as normal labels and are blasted at `EndMap` with
the selection text colours.

### 15.2 Watermarks

`RenderWatermarks` gathers `WatermarkInstance`s from the map definition and from visible layer
definitions (respecting each instance's `Viewer`/`WMS` usage), loads the referenced
`WatermarkDefinition`, applies any per-instance position/appearance overrides, and calls
`ds->StylizeWatermark(dr, wdef, drawWidth, drawHeight, saveWidth, saveHeight)`.

`StylizationEngine::StylizeWatermark` turns the watermark content into a single point-usage symbol
instance, adjusts its colours/opacity for the watermark transparency, and places it at the configured
XY position or tiles it across the image. A watermark is therefore drawn as one more symbol over the
finished layer stack, not as a separate post-process.

---

## 16. Encoding the output

`CreateImageFromRenderer` (`ServerRenderingService.cpp`) calls `AGGRenderer::Save`. `AGGRenderer` has
two modes:

- **`META`** — return the raw framebuffer (`width * height * 4` bytes) so `RenderTileFromMetaTile` can
  crop subtiles without re-rendering. No encoding.
- **Everything else** — `AGGImageIO::Save` (`Common/Renderers/AGGImageIO.cpp`) encodes the buffer:
  - `PNG` — libpng, RGBA or RGB depending on transparency;
  - `PNG8`/`GIF` — quantized to a palette (MapGuide can build a palette from the colour expressions
    collected during stylization, via `MgMappingUtil::ParseColorStrings`);
  - `JPG`, `TIF` — encoded accordingly.

The resulting bytes are wrapped in an `MgByteSource` with the matching MIME type and returned as an
`MgByteReader`. That reader is what the HTTP handler sends back to the client.

Note the `format` string does **not** select a different renderer, only an encoder. `HasColorMap(format)`
is true for `PNG8` and `GIF`, which is what triggers the colour-palette extraction.

---

## 17. Tiles, metatiles, XYZ, UTFGrid and dynamic overlays

All of these reuse `RenderMapInternal`/`RenderLayers`; the differences are in the view and the
background:

| Operation | Entry | Difference from `RenderMap` |
|-----------|-------|-----------------------------|
| `RenderTile` | `RenderTileInternal` | Renders only the layers of one base layer group; transparent background; `requiresClipping=false`, `localOverposting=true`, `tileExtentOffset` set; `expandExtents=true` so features straddling the edge contribute. |
| `RenderTileXYZ` | `RenderMetatileXYZ` | Computes the extent for an XYZ/slippy tile from the map's SRS and the `x/y/z` indices (`ComputeXYZTileExtents`), then calls `RenderMapInternal` directly with the tile background/overposting settings; returns a metatile object (factor 1 for a plain tile). |
| `RenderMetatile` | `RenderMetatile` | Renders a larger image (a factor × the requested tile) once via `RenderTileInternal`. |
| `RenderTileFromMetaTile` | `RenderTileFromMetaTile` | Copies a subtile out of the metatile framebuffer and encodes it; no stylization. |
| `RenderTileUTFGrid` | `RenderTileUTFGrid` | Uses `UTFGridRenderer`/`UTFGridContent` to produce a JSON grid of feature ids for client-side hit-testing, not an image. |
| `RenderDynamicOverlay` | `RenderDynamicOverlay` | Renders a subset of layers (dynamic layers and/or base layers, per the options) onto a transparent background for client-side compositing, rather than a full map image. |

The metatile path is why `AGGRenderer::Save(META, ...)` returns the raw buffer: one expensive render is
amortized across many tile encodes.

---

## 18. Coordinate systems, units and scale

These values are easy to confuse and they drive most "the map is empty / offset / scaled wrong" bugs:

| Value | Where it lives | Meaning |
|-------|----------------|---------|
| Map CS (`SRS`) | `MgMap::GetMapSRS()` | The MCS in which the extent, view centre and all drawing coordinates are expressed. |
| Layer CS | Feature class spatial context | The CS of the data returned by the provider. |
| `metersPerUnit` | `MgMap::GetMetersPerUnit()` | MCS units per metre. |
| `mapScale` | request / `MgMap::GetViewScale()` | Dimensionless 1:N scale. |
| `dpi` | `MgMap::GetDisplayDpi()` | Pixels per inch of the output. |
| `drawingScale` | `AGGRenderer::GetDrawingScale()` | MCS units per pixel — used for arc tessellation and screen-size conversion. |

The layer→map transform is obtained by `TransformCache::GetLayerToMapTransform` from the feature
class's spatial context and cached for the operation. `ExecuteFeatureQuery` uses the inverse
(map→layer) only to transform the request window into the provider's CS; the geometry itself is
transformed back to MCS while loading into `LineBuffer`. Raster uses the same layer→map transform but
expresses it as a `TransformMesh` for warping rather than transforming points.

If the map SRS cannot be resolved, `RenderMapInternal` does not fail: it leaves `dstCs` null, and each
layer that needs a transform will fail and be logged individually. If a layer has no spatial context,
its geometry is assumed to be in MCS. Both behaviours are worth remembering when debugging.

---

## 19. Caches, pools and performance

The pipeline is cache-heavy because a map can contain many layers and many features:

| Cache | Location | Scope |
|-------|----------|-------|
| Layer definition cache | `MgCacheManager::GetResourceLayerDefinitionCacheItem` | Parsed `MdfModel` per layer resource, shared across requests |
| Symbol definition cache | `SEMgSymbolManager` / `RSMgSymbolManager` | Parsed symbols and image data, per render |
| Transform cache | `TransformCacheMap` in `StylizeLayers` | Layer→map transforms, per operation |
| Expression/filter cache | `GeometryAdapter` maps keyed by MDF pointer | Per feature-type style, per layer |
| Evaluated style cache | `m_hAreaSymCache`, `m_hLineSymCache`, `m_hPointSymCache` | Constant (non-expression) `RS_*` styles |
| Style-engine rule cache | `StylizationEngine::m_rules` | Compiled rule filters and symbol instances per composite type style |
| `LineBuffer` pool | `SE_BufferPool` / `LineBufferPool` | Avoids per-feature allocation |
| Marker image cache | `AGGRenderer::m_imsym` | Rendered W2D markers |

Costs to keep in mind:

- The simple line-style multi-pass path and the composite rendering-pass loop can each turn one FDO
  query into several (`RSMgFeatureReader::Reset()` re-executes the query).
- Raster queries may be serialized by the global raster lock.
- Raster images are clamped by `MaxRasterImageWidth`/`MaxRasterImageHeight`; a large raster layer at a
  low scale is the usual cause of a slow first tile.
- `RenderMap` records timings into `ProfileRenderMapResult` (per layer, per selection, per watermark,
  per image encode) when a profile object is supplied; this is the supported way to see where a request
  spends its time.

---

## 20. Where to change what

| Task | File(s) |
|------|---------|
| HTTP parameters, `GETMAPIMAGE` behaviour | `Web/src/HttpHandler/HttpGetMapImage.cpp`, `Web/src/openapi/openapi.yaml` |
| View→extent math, renderer/stylizer setup, selection/watermark passes | `Server/src/Services/Rendering/ServerRenderingService.cpp` |
| Operation packet handling and result streaming | `Server/src/Services/Rendering/OpRenderMap.cpp`, `OpRenderTile*.cpp`, `OpRenderDynamicOverlay.cpp` |
| Layer iteration, feature/raster query construction, per-layer error handling | `Server/src/Services/Mapping/MappingUtil.cpp` |
| `MgFeatureReader` → `RS_FeatureReader` adaptation, AGF→`LineBuffer` | `Server/src/Services/Mapping/RSMgFeatureReader.cpp` |
| Simple style processing, adapter selection, line multi-pass | `Common/Stylization/DefaultStylizer.cpp` |
| Per-feature rule evaluation and `RS_*` style evaluation | `Common/Stylization/{Point,Polyline,Polygon}Adapter.cpp`, `GeometryAdapter.cpp` |
| Composite style processing, rendering passes, transforms | `Common/Stylization/StylizationEngine.cpp` |
| Symbol definition → `SE_*` conversion | `Common/Stylization/SE_StyleVisitor.cpp` |
| Symbol resource loading/caching | `Server/src/Services/Mapping/SEMgSymbolManager.cpp` |
| Screen-space style application, `SE_Renderer` | `Common/Stylization/SE_Renderer.cpp`, `SE_RendererStyles.h` |
| Abstract renderer contract | `Common/Stylization/Renderer.h` |
| AGG rasterizer, framebuffer, image encoding | `Common/Renderers/AGGRenderer.cpp`, `AGGImageIO.cpp`, `agg_context.h` |
| Label collection, stitching, overposting | `Common/Stylization/LabelRenderer.cpp`, `LabelRendererLocal.cpp`, `SimpleOverpost.cpp` |
| Raster/grid styling | `Common/Stylization/RasterAdapter.cpp`, `GridStylizer.cpp`, `GridData.cpp` |
| Raster data model and band container | `Common/Stylization/RS_Raster.h`, `Band.h`, `BandData.h`, `GridData.h` |
| Internal geometry container | `Common/Stylization/LineBuffer.h/.cpp`, `LineBufferPool` |
| Style/symbol model and XML | `Common/MdfModel/**`, `Common/MdfParser/**` |
| Expression functions available to styles | `Common/Stylization/ExpressionFunction*.cpp`, `ExpressionHelper.cpp` |
| Runtime map / layer order / display order | `Common/MapGuideCommon/MapLayer/Map.cpp`, `Common/PlatformBase/MapLayer/{MapBase,LayerCollection}.cpp` |

---

## 21. Debugging and sharp edges

**Where the pipeline reports itself.** In a Debug build, `MgMappingUtil::StylizeLayers` logs
`**MAPSTART**`, `**LAYERSTART**`, `**Stylizing**` (with the query extent and filter), `**LAYEREND**`
(with timings), and `**MAPDONE**`. A blank layer that still logs `**Stylizing**` had a query that
returned no features (or a style that filtered them all out); a layer that never reaches
`**Stylizing**` was skipped for visibility/scale/refresh. Read those lines before touching style XML.

**Blank or partial map.** Check, in order: the requested extent/scale (a wrong `metersPerUnit` or
`dpi` moves the extent), layer visibility and scale ranges, the map background alpha (tiles use a fully
transparent background; a client that does not composite will show nothing), and whether one layer's
query failed and was caught. `RenderMap` with profiling (`ProfileRenderMapResult`) gives per-layer
timings and errors.

**A layer is drawn more than once.** Check the simple line multi-pass path
and the composite rendering-pass loop
([§8](#8-the-simple-style-model-in-detail), [§9](#9-the-composite-style-model-stylizationengine)). Both
call `Reset()` and re-execute the query. A
provider that does not support re-execution, or whose query is non-deterministic, will show up here.

**Composite wins over simple.** If a scale range contains any `CompositeTypeStyle`, all simple
`PointTypeStyle`/`LineTypeStyle`/`AreaTypeStyle` entries in that same range are ignored
([§7](#7-from-a-feature-to-draw-calls-defaultstylizer)). Mixing the
two models in one range is usually a mistake.

**Labels.** They are drawn after everything, so they can cover geometry from a later layer; that is by
design. Missing labels are usually rule filters, empty text, scale limits, or overpost rejection.
For tiles, label placement depends on `LabelRendererLocal` and `tileExtentOffset`; a label that appears
in one tile but not its neighbour is usually a boundary/overpost interaction, not a query difference.

**Raster.** A raster layer with `RESAMPLE` gets an image already sized to the request; if the provider
does not support `RESAMPLE`, the behaviour is provider-specific. The global raster lock serializes
concurrent raster rendering when enabled. Check `MaxRasterImageWidth`/`MaxRasterImageHeight` before
assuming the data is wrong.

**Coordinate systems.** A null `dstCs` does not abort the render; layers fail individually. A layer
with no spatial context is treated as already in MCS. Both are silent unless you read the log.

**Release versus Debug.** Do not validate a rendering fix only in a Debug (ASan) build. The optimizer
changes assumptions about `this` and removes null guards; run the affected suite or map render in both
configurations. See `AGENTS.md` and `CPP_STYLE.md` for the NULL-`this` note.

**Memory ownership.** The pipeline is refcounted throughout (`Ptr<>`, `FdoPtr<>`, `MgReader`,
`MgFeatureReader`, style caches). The common defects are dereferencing a counted getter inline and
parking a counted result in a raw pointer; see the memory-leak sections of `AGENTS.md` and the
`docs/*memory-leaks.md` records before changing ownership in this area.

---

## Appendix A — worked trace of a two-layer map

Map: one area layer (parcels) and one raster layer (imagery), the raster above the parcels, viewer
requests `GETMAPIMAGE` at 1024×768, scale 1:5000.

1. `MgHttpGetMapImage::Execute` opens the runtime `MgMap` and `MgSelection`.
2. `MgServerRenderingService::RenderMap` computes the MCS extent from centre, scale, 1024, 768, DPI and
   meters-per-unit. It creates `AGGRenderer(1024, 768, bg, bClip)`.
3. `RenderMapInternal` resolves the map SRS, creates `SEMgSymbolManager`/`DefaultStylizer`, and calls
   `StartMap`; `m_xform` now maps MCS→pixels.
4. `RenderLayers` calls `StylizeLayers` with the layer collection. The raster layer is first in the map
   definition (on top), the parcel layer second (below).
5. `StylizeLayers` iterates from index 1 to 0:
   1. **Parcels (vector, below):** finds the 1:5000 scale range, computes the layer→map transform from
      the feature class spatial context, builds an envelope-intersects query in layer CS, calls
      `SelectFeatures`. For each polygon it loads the AGF into a `LineBuffer` (transformed to MCS),
      evaluates the area rule filter, evaluates the `AreaSymbolization2D` into an `RS_FillStyle`,
      clips to the map bounds + outline offset, calls `StartFeature`, `ProcessPolygon`, adds a
      centroid label, and frees the buffer. `EndLayer`.
   2. **Imagery (grid, above):** computes the clipped extent, asks for a `RESAMPLE`d raster at the pixel
      size, wraps it in `RS_Raster`, runs `GridStylizer` to apply the colour style, and calls
      `ProcessRaster`. `EndLayer`.
6. `RenderSelection` runs if a selection exists: it re-queries only the selected parcel ids with
   override filters and paints them with the selection fill/stroke.
7. `RenderWatermarks` draws any watermark symbols over the map.
8. `EndMap` blasts the queued parcel labels.
9. `CreateImageFromRenderer` encodes the buffer to PNG and returns it.

The parcel polygons and the raster are both in the same 1024×768 buffer; the raster's `ProcessRaster`
blended over the parcel pixels because it was drawn after them, and that is the "composite".

---

## Appendix B — glossary

| Term | Meaning |
|------|---------|
| **MCS** | Map coordinate system. The CS the map's extent and all drawing coordinates use. |
| **Layer CS** | The coordinate system of the data returned by a feature provider (its spatial context). |
| **Scale range** | A `[MinScale, MaxScale)` band of a layer definition containing the styles used at that map scale. |
| **Feature type style** | The per-geometry-kind style container (`PointTypeStyle`, etc.) inside a scale range. |
| **Rule** | A style plus an FDO filter; the first matching rule is used for a feature. |
| **Symbolization** | The paint description attached to a rule (fill/stroke/marker, or composite symbol instances). |
| **`LineBuffer`** | MapGuide's compact internal geometry container, in MCS, with clipping/centroid support. |
| **Simple style model** | `PointTypeStyle`/`LineTypeStyle`/`AreaTypeStyle` → `RS_*` styles → `Renderer::Process*`. |
| **Composite style model** | `CompositeTypeStyle` → reusable `SymbolDefinition`s → `SE_*` screen-space styles → `SE_Renderer::Process*`. |
| **Overposting** | The process of rejecting labels/symbols that would overlap already-drawn labels or exclusion regions. |
| **Metatile** | A larger-than-requested render from which several tiles are cropped without re-stylizing. |
| **`RESAMPLE`** | The FDO raster function MapGuide uses to request an image at a chosen extent/resolution. |
| **Cell / pixel** | One value location in a raster grid; called a pixel when displayed. |
| **Band / channel** | One full grid of values over the raster's extent; either a colour component (RGB) or an independent measurement (Data). |
| **Resolution** | The ground size of one raster cell, derived from the raster's extent and dimensions. |
| **Resampling** | Converting a raster from one grid to another (downsampling or upsampling); the filter matters for categorical data. |
| **NoData** | A designated value (or alpha channel) meaning "no measurement here", rather than a real value to style. |
| **Overview** | A precomputed lower-resolution copy of a raster, used to make zoomed-out rendering cheap. |
| **Georeferencing** | The mapping from raster (column, row) to map (x, y); in this path, the raster extent plus its dimensions. |

---

*This document describes behaviour observed in `branches/4.0/MgDev` r10295. Line-level references can
drift as the branch advances; prefer the named classes and functions over line numbers when searching.
If you change any behaviour described here, update this file in the same git change (it lives under
`docs/`, which is git-tracked, unlike the source trees).*
