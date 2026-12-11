# FDO provider memory leaks (LeakSanitizer findings)

This note records the memory leaks that the GDAL, OGR, SHP, SDF, WMS, WFS and King Oracle provider suites reported on Linux
x64 under the ASan/LSan-instrumented Debug build, what was fixed, and what is deliberately left in
place. It is the provider-side companion to [docs/fdo-core-memory-leaks.md](./fdo-core-memory-leaks.md),
which covers the FDO Core suite.

Paths below are relative to the FDO source root (`fdo/` on the host, `/tmp/work/src` inside the build
container). The SQLite provider suite reported no leaks in this pass, and none of the leaks below are
in the SQLite provider; the suite's later leak (r8375, the "Default" spatial-context test) is recorded
at the end of [Leaks that were fixed](#leaks-that-were-fixed).

## How the report is produced

The provider suites run from their build directories the same way the FDO Core suite does, but GDAL
and SHP need FDO installed at its packaging location first:

```sh
# inside the interactive build container
export NLSPATH=/tmp/work/build_area/fdo/nls/linux/en_US/%N
cmake --build . --target install

cd Providers/SDF/Src/UnitTest  && ./UnitTest
cd Providers/GDAL/Src/UnitTest && LD_LIBRARY_PATH=/usr/local/fdo-4.2.0/lib64 ./UnitTest
cd Providers/WFS/Src/UnitTest  && ./UnitTest   # queries public WFS servers
cd Providers/WMS/Src/UnitTest  && ./UnitTest   # queries public WMS servers
```

The WMS suite is opt-in in `run_fdo_tests.sh` (`--with-wms`), like the public-server WFS suite, because
its results depend on hosts that come and go. Its registry name can also be passed to the unit test
binary to run a single suite, which is how the leaks below were attributed to individual tests:

```sh
cd Providers/WMS/Src/UnitTest
./UnitTest WmsTestCustomCommands
```

The SHP suite additionally needs the system locales (`en_US`, `en_US.UTF-8`, `fr_FR`, `ja_JP.EUC-JP`)
and a reset of `Providers/SHP/TestData` from the sources; `run_fdo_tests.sh` does both before it runs
the suite.

Records are aggregated by allocation stack, so a record shows the *allocating* frames, not the
ownership chain that failed to release an object. A record is *direct* when the chunk is not
reachable from any root at exit, and *indirect* when it is only reachable from another leaked chunk.
The recurring shapes in these suites are:

- **A caught exception chained as a cause but never released.** `FdoException::Create(message, cause)`
  and `FdoException::SetCause(cause)` both AddRef the cause (the outer exception owns it), but the
  code that created it still holds its own reference and must release it — `e->SetCause(Create(...))`
  leaks the cause.
- **A caught exception that is neither rethrown nor released** (in particular an empty
  `catch (...)`, which loses the reference to an `FdoException*` entirely).
- **A raw pointer that outlives an exception.** When the release of a resource is written on the
  normal path only (e.g. after the reader is built), an exception thrown between acquisition and
  release leaks it.
- **A reference returned by an AddRef'ing getter that is dropped.** FDO collections return AddRef'd
  items from `GetItem()`/`FindItem()`, and `FdoPtr(T*)` *attaches* without adding a reference, so
  wrapping the result of a `dynamic_cast` (which may be `NULL`) in an `FdoPtr` silently drops the
  reference whenever the cast fails.
- **A destructor that does not exist.** A constructor that throws runs no destructor, so anything
  acquired on the way in has to be released in a `catch (...)` block.
- **A value the parser discards on its error path.** A grammar whose actions hand a freshly
  created object to a *second* owner (here `AddNode()`/`AddNodeToDelete()` AddRef into the parse
  context) leaves the parser holding a reference it only releases when the symbol reaches a
  reduction. A syntax error discards symbols instead, so every node on the stack at the error
  leaks - and for a grammar that parses "is this a constraint I understand?" clauses, an error is
  the normal answer, not an exceptional one. Fix it with `%destructor` declarations (see
  **Generated parsers** below); releasing the values from the parse context's abort path instead
  would over-release the nodes whose stack reference an action already consumed.
- **A recursion that re-references its own result.** A function that hands back an owned reference and
  then returns `FDO_SAFE_ADDREF(Recurse(...))` drops the reference the recursive call returned — one
  leaked reference per level of depth, on whichever object the recursion ended up finding. Pass the
  result through instead.
- **An owned raw pointer with nobody to release it.** A member, or a container of raw pointers,
  populated with the result of a `Create()` or of an AddRef'ing call is freed only if something
  explicitly releases it: `std::map::clear()` and a defaulted destructor do not, so the objects stay
  alive for the life of the process. Release the elements as the container is emptied — `FdoPtr` is
  only ever used as a local or as a class member, never as a container element.
- **A second call that overwrites the handles the first one set up.** An `Open()` that re-creates the
  environment, schema and databases it owns leaks everything the previous call created. Releasing
  that state first is the fix; turning the second call into a no-op is not, because a caller is
  allowed to change connection properties on a live connection and then re-open it to have them
  applied.
- **A helper that holds a counted reference to the object that owns it.** A capability or processor
  created by a connection and stored in one of the connection's raw members, which then AddRefs the
  connection, forms a reference cycle: the connection can never reach zero references, so its whole
  graph — schema manager, cached schema elements, DB handles and capability caches (for an expression
  capability, the whole deep-copied standard-functions graph) — is leaked, and it leaks it *per
  connection*. The destructor cannot break the cycle because it never runs. Such helpers must keep a
  non-owning back-pointer; the connection already owns the helper.

## Leaks that were fixed

| Suite | Defect | File(s) | Mechanism |
|---|---|---|---|
| GDAL | `FdoRfpConnection::SetConfiguration` nested a parse failure as a cause without releasing the caught exception | `Providers/GDAL/Src/Provider/FdoRfpConnection.cpp` | The 3 `ReadXml` catch blocks now hold the caught exception in an `FdoPtr<FdoException>` before wrapping it, so the incoming reference is released even though the new exception owns the cause. This was the entire GDAL leak (4 exception objects plus their message buffers). |
| SHP | `ShpConnection::GetLpSchema` nested a schema-not-found failure without releasing the caught exception | `Providers/SHP/Src/Provider/ShpConnection.cpp` | Same cause-ownership fix. |
| SDF | `SdfConnection::Open` nested a "not an SDF file" failure without releasing the caught exception | `Providers/SDF/Src/Provider/SdfConnection.cpp` | Same cause-ownership fix. |
| SDF | `SdfConnection::Open` re-initialised `m_env` / `m_dbSchema` / `m_dbExtendedInfo` on every call | `Providers/SDF/Src/Provider/SdfConnection.cpp` | `Open()` overwrote the handles it owns, so `MasterTest::selectSpatialExtentsTest` — which opens the same connection twice — leaked the first open's SQLite database graphs (this was the single largest SDF leak). `Open()` still re-runs its initialisation, because a caller that changes connection properties on a live connection depends on that, but it releases the previous open's databases, schema and environment (`CloseDatabases()`) first. `CloseDatabases()` clears `m_bCreate`, so that caller-set flag is restored around it. |
| SDF | `SdfUpdate::Execute` only released the optimizer's filter on the success path | `Providers/SDF/Src/Provider/SdfUpdate.cpp` | The optimized filter is held in an `FdoPtr<FdoFilter>` and the reader in an `FdoPtr<SdfUpdatingFeatureReader>`, so a constraint violation raised while validating the update (which throws out of the reader constructor) still releases both. |
| SDF | `SdfSelect::Execute` same raw-filter-on-the-success-path issue | `Providers/SDF/Src/Provider/SdfSelect.cpp` | Same `FdoPtr` treatment for the optimized filter and for the computed-property definition collection returned by `ProcessComputedIdentifiers()`. |
| SDF | `FdoExpressionEngineUtilDataReader` constructor left raw members behind when it threw | `Utilities/ExpressionEngine/Src/Util/FdoExpressionEngineUtilDataReader.cpp` | A throwing constructor does not run the destructor, so the raw members (`m_resultsStack`, `m_binReader`, `m_propIndex`, the order-by readers) are now released in a `catch (...) { ...; throw; }`. |
| SDF | `SdfDeleteDataStore::Execute` threw "file does not exist" without releasing the multibyte copy of the file name | `Providers/SDF/Src/Provider/SdfDeleteDataStore.cpp` | `mbsName` is `new char[]`'d for `fopen`, and the throw for a failed `fopen` came *before* the existing `delete [] mbsName`, so every DeleteDataStore against a missing file lost the buffer (45 B for the fixture's file name). That is the normal case for `ExtendedSelectTest::CreateSDF_SPchars`, which pre-deletes a datastore it does not expect to exist — so it only showed on a clean `TestData` tree, which is why the recorded 0 B baseline hid it. The buffer is now released before the throw. |
| SHP | `ShpLpClassDefinition::ConvertLogicalToPhysical` overwrote `m_physicalColumns` | `Providers/SHP/Src/Provider/ShpLpClassDefinition.cpp` | A class definition that had already been populated by `ConvertPhysicalToLogical()` leaked its `ColumnInfo` (which owns a variable-length buffer allocated by a custom `operator new`); the old column info is now deleted first. |
| SHP | `ShpSelectAggregates::Execute` leaked `selAggrList` when no aggregate could be optimised | `Providers/SHP/Src/Provider/ShpSelectAggregates.cpp` | The empty list (and the list left behind by the non-optimizable path) is now deleted before falling back to the generic select-aggregates path. |
| SHP | Test code did not release AddRef'ing getters and `Create()` results | `Providers/SHP/Src/UnitTest/FdoExpressionFunctionTest.cpp` | `TestXYZMFunction` leaked the whole standard-functions graph returned by `GetExpressionCapabilities()` / `GetFunctions()`; those, and the reassigned locals in `AddXYZMFeature`, are now held in `FdoPtr`. This accounted for ~570 KB of the SHP report. |
| SDF | `SdfQueryOptimizer::recno_list_intersection` returned from inside the merge loop | `Providers/SDF/Src/Provider/SdfQueryOptimizer.cpp` | The two `return ret;` statements sat inside the loop, past the `delete left; delete right;` the caller is documented to rely on; reaching the end of either input skipped the disposal. They now `break` so the common disposal runs. |
| SDF | `SdfQueryOptimizer::recno_list_union` returned the non-`NULL` input when the other was `NULL` | `Providers/SDF/Src/Provider/SdfQueryOptimizer.cpp` | The union of "all features" (`NULL`) with a feature list is still "all features", so it now disposes of both inputs and returns `NULL` instead of leaking the list it did not return. |
| SDF | `SdfQueryOptimizer::ProcessSpatialCondition` shadowed `rl` in the non-axis-aligned branch | `Providers/SDF/Src/Provider/SdfQueryOptimizer.cpp` | The inner `recno_list* rl = new recno_list;` hid the outer variable, so the R-Tree result was leaked *and* `NULL` pushed as the condition's result. The branch now assigns to the outer variable. |
| SDF | `SdfQueryOptimizer::ProcessSpatialCondition` pushed no result for a geometry with unusable extents | `Providers/SDF/Src/Provider/SdfQueryOptimizer.cpp` | The Intersects/Contains/Within/Inside/Crosses branch only pushed a feature list inside its bounds check, leaving the filter stack and the result stack out of step; `GetResult()` then dropped the surplus entries. It now pushes `NULL` ("no features excluded") in that case. |
| SDF | `SdfDeletingFeatureReader` leaked the pending feature keys when it was not read to the end | `Providers/SDF/Src/Provider/SdfDeletingFeatureReader.cpp` | The `BinaryWriter`s accumulated in `m_keysToDelete` were only freed by the `ReadNext()` call that reports the end of the reader; the destructor now frees whatever is left, and `ReadNext()` clears the vector once it has disposed of them. |
| SDF | `SdfImpExtendedSelect::ExecuteScrollable` wrapped a `dynamic_cast` of an AddRef'd collection item in an `FdoPtr` | `Providers/SDF/Src/Provider/SdfImpExtendedSelect.cpp` | `FdoPtr<FdoComputedIdentifier> id = dynamic_cast<FdoComputedIdentifier*>(selectList->GetItem(i))` dropped the reference held by `GetItem()` whenever the item turned out not to be a computed identifier, leaking every select-list identifier (the last 960 B of the SDF report). The item is now held in an `FdoPtr<FdoIdentifier>` and the cast result is a raw pointer; the same treatment is applied to the `props->FindItem()` cast next to it. |
| SDF | `FdoExpressionEngineImp::PushIdentifierValue` copied a String property value onto the heap and handed it to an API that copies again | `Utilities/ExpressionEngine/Src/FdoExpressionEngineImp.cpp` | The `FdoDataType_String` case allocated `new wchar_t[...]` and passed it to `ObtainStringValue()`, which only copies the text into an `FdoStringValue`; the buffer leaked once per string property read (7 records). The copy is gone — the reader's string is passed directly. |
| SDF | DateTime range-constraint values were read into raw pointers | `Utilities/TestCommon/Src/TestCommonConstraints.cpp` | `FdoDataValue* valMin = pConstrR->GetMinValue();` (and `valMax`) dropped the reference returned by the AddRef'ing getters, leaking the four `FdoDateTimeValue` objects read by `SchemaDb::ReadDataPropertyDefinition`'s range-constraint path. Both are now `FdoPtr<FdoDataValue>`. |
| SDF+SHP | `TestSubstrFunction`'s "expected error" catch never released the exception it matched | `Utilities/TestCommon/Src/TestCommonExpressionFunctionW.cpp`, `Providers/SHP/Src/UnitTest/FdoExpressionFunctionTest.cpp` | The test asserts on the message of the exception the provider throws for `Substr(byte_val, 2)`; the matching branch fell through without releasing it (only the mismatch branch rethrew). The matched exception is now released. |
| SHP | `ShpLpClassDefinition` constructor leaked its `ColumnInfo` when construction failed | `Providers/SHP/Src/Provider/ShpLpClassDefinition.cpp` | The class registers itself with its parent schema at the end of the constructor, and that registration can throw (duplicate class name). A throwing constructor runs no destructor, so the column info allocated by the conversion is now freed in a `catch (...) { ...; throw; }`. `ConvertLogicalToPhysical`'s existing catch also nulls the member so the destructor cannot double free it. |
| SHP | `ShpConnection::CreateSpatialContext` and `GetPhysicalSchema` dropped the reference returned by `ShpSpatialContextCollection::FindItem()` | `Providers/SHP/Src/Provider/ShpConnection.cpp` | `while (mSpatialContextColl->FindItem(newName))` (two name-deduplication loops) discarded an AddRef'd spatial context per hit; each lookup is now held in an `FdoPtr` on the iteration. |
| SHP | `ShpLpClassDefinition::ConvertLogicalToPhysical` kept raw pointers around the spatial context lookups used to write the PRJ file | `Providers/SHP/Src/Provider/ShpLpClassDefinition.cpp` | `ShpSpatialContextCollection* scs = m_connection->GetSpatialContexts();` left the connection's collection AddRef'd forever (48 B) and `ShpSpatialContext* sc = scs->GetItem(scName);` did the same for the spatial context just created by `CreateSpatialContext` (160 B, plus its WKT/name buffers). Both are now `FdoPtr`s. |
| SHP | Test code swallowed the exception thrown by `FdoIConnection::Open()` | `Providers/SHP/Src/UnitTest/SelectTests.cpp` | `analyze_polygons()` and `select_large_geometries()` skipped unusable test files with an empty `catch (...)`, losing the `FdoException*` that `Open()` threw from `InitConnectionPaths()`. Both now catch `FdoException*`, release it, and continue. |
| WFS | `FdoWfsConnection::Close` cleared `mSchemaMap` without releasing the schema collections the map owned | `Providers/WFS/Src/Provider/FdoWfsConnection.h`, `Providers/WFS/Src/Provider/FdoWfsConnection.cpp` | The map held raw pointers whose reference was added on insert (`mSchemaMap.emplace(cName, FDO_SAFE_ADDREF(...))`), so `clear()` — and the defaulted destructor — dropped them instead of releasing them, leaking a whole schema collection per cached class name (128 B). It keeps its raw pointers and now empties itself through a `_disposeSchemaMap()` helper that releases every value and then clears, which both `Close()` and the destructor call, so neither path can drop an element. |
| WFS | `FdoWfsDescribeSchemaCommand` never released `mClassNames` | `Providers/WFS/Src/Provider/FdoWfsDescribeSchemaCommand.h` | The command created its string collection with `FdoStringCollection::Create()` into a raw member and had an empty destructor, so every DescribeSchema command leaked it (32 B); `SetClassNames` also leaked the collection it replaced. The member is a `FdoStringsP` now, which releases the old collection on reassignment and the current one on destruction. |
| WFS | The WFS test suite discarded the result of `FdoISpatialContextReader::GetExtent()` | `Providers/WFS/Src/UnitTest/WfsTestSpatialContexts.cpp` | The `_DEBUG` dump block called `reader->GetExtent()` twice and threw the first result away; `GetExtent()` returns a new `FdoByteArray` that the caller owns (184 B, plus the polygon buffer it wraps in the FGF geometry factory). The first call is held in an `FdoPtr` now, as the second one already was. |
| King Oracle | `FilterProcessorTests` started each test with a `DROP TABLE` cleanup whose failure it swallowed with a nameless catch | `Providers/KingOracle/src/KgOraUnitTest/FilterProcessorTests.cpp` | `catch (FdoException *) { }` (3 places) lost the exception `c_KgOraSQLCommand::ExecuteNonQuery` throws when the table does not exist yet, leaking the exception object (40 B) and its message buffer (164 B) per test. Each catch now names the exception and releases it. |
| WMS | `FdoOwsHttpHandler::_translateError` passed a freshly created exception straight to `FdoException::SetCause` | `Utilities/OWS/Src/FdoOwsHttpHandler.cpp` | `SetCause` takes a reference of its own (`FDO_SAFE_ADDREF(cause)`), so nesting `e->SetCause(FdoException::Create(...))` leaked the cause: the creating reference was never dropped. The 3 HTTP-returned-error/default branches now create the cause into a local, hand it to `SetCause`, and release it, the same treatment `FdoWmsServiceMetadata` already had. |
| WMS | The suite's "this server used to work" tests threw their exception away | `Providers/WMS/Src/UnitTest/*.cpp` | These tests assert that a *dead* server still fails, so they replaced `catch (FdoException* e) { fail(e); }` with a bare `catch (...) { failed = true; }`, and the handle of the exception `FdoOwsHttpHandler::Perform()` throws out of `FdoIConnection::Open()` was lost. 15 such catches (14 `catch (...)`, plus the nameless `catch (FdoException*)` in `WmsTestSelect::testServer1`) now name the exception, release it, and still record the failure. 6 of the suite's 7 direct leaks were this pattern — one 40 B exception per test that reached a throwing `Open()`; the 7th was the `SetCause` cause below, which these tests leaked indirectly as well. |
| WMS | `FdoWmsConnection::FindLayer` kept one reference per recursion level on the layer it found | `Providers/WMS/Src/Provider/FdoWmsConnection.cpp` | The recursive branch took the owned reference the recursive call returned and wrapped it in another `FDO_SAFE_ADDREF`, dropping the first, so a layer found at depth *d* came back carrying *d* references that nobody owned — the deeper the layer, the more it leaked. Once the capabilities tree was destroyed, a looked-up layer could no longer reach zero references and stayed alive with everything it owns (its child-layer, style, dimension and bounding-box collections, its styles, bounding boxes and string buffers) — the 141,904 B that remained in the WMS report after the direct leaks were plugged. The function returns exactly one owned reference on every path now: a direct hit takes its own reference while the loop-local `FdoPtr` is still alive, and a recursive hit is passed through instead of being re-AddRef'd. |
| WMS | `FdoWmsFeatureReader::GetString` and `GetRaster` dropped the reference `GetItem()` returned while copying a class's base properties | `Providers/WMS/Src/Provider/FdoWmsFeatureReader.cpp` | When the selected class has no properties of its own — a child layer inherits its whole property set from its parent — the reader assembles the list with `props->Add (baseProps->GetItem (i))`. `GetItem()` returns a counted reference and `Add()` takes its own, so the caller's reference was lost once per base property per call: the parent class's `FeatId` data property and `Raster` raster property, plus everything those own (the raster data model and their name/description strings) — 1,056 B in 10 allocations. Every record is indirect because each property and its lazily created schema attribute dictionary form a counted/raw pair, so LeakSanitizer reaches each property through the dictionary's raw `m_parent` back-pointer. Both loops hold the item in an `FdoPtr` now. |
| MySQL | `FdoRdbmsPvcInsertHandler` never initialised, and its destructor never freed, the query cache slots | `Providers/GenericRdbms/Src/Fdo/Pvc/FdoRdbmsPvcInsertHandler.cpp` | The default constructor left all `QUERY_CACHE_SIZE` (10) slots with indeterminate `qid`/`bindHelper`/`bindProps`, and the destructor only cleaned up when `qid != -1` *and* the connection was open, so the bind helper and property bindings of every unused slot leaked — 2 sites × 75,088 objects, 4.2 MB, the largest single item in the report. The constructor now initialises every slot and the destructor walks all of them, keeping only the cursor release conditional on an open connection. |
| MySQL | `FdoRdbmsSelectCommand::GetOptimizedFeatureReader` leaked its aggregate-select list when it fell back to the generic reader | `Providers/GenericRdbms/Src/Fdo/FeatureCommands/FdoRdbmsSelectCommand.cpp` | `FdoRdbmsConnection::GetOptimizedAggregateReader()` returns `NULL` for the base class *without* taking ownership of `selAggrList` (only the SQLServer override may consume it), so the list and its elements were leaked on every non-optimizable aggregate select. Both are now disposed when the returned reader is `NULL`. |
| MySQL | `FdoRdbmsMySqlFilterCapabilities` held a counted reference back to its own connection | `Providers/GenericRdbms/Src/MySQL/Fdo/FdoRdbmsMySqlFilterCapabilities.h`, `.../FdoRdbmsMySqlFilterCapabilities.cpp` | The constructor did `m_parent = FDO_SAFE_ADDREF(parent)` for a `FdoPtr<FdoRdbmsMySqlConnection>` member. The connection stores this object in its raw `mFilterCapabilities` member, so the pair formed a cycle: the first `GetFilterCapabilities()` call (made by `FdoRdbmsSelectCommand::Execute`) made the connection un-freeable, which leaked the connection's whole graph — its schema manager and everything the schema cache had read, the MySQL client handles, the connection property dictionary, and the deep-copied standard-functions graph cached by its expression capabilities (5.4 MB alone). `m_parent` is a non-owning `FdoRdbmsMySqlConnection*` now, matching the raw back-pointer `FdoRdbmsSelectAggregates::mIConnection` already uses. |
| MySQL | Test code leaked connections, commands and readers by holding them in raw pointers | `Providers/GenericRdbms/Src/UnitTest/MySql/MySqlFdoForeignSchemaTest.cpp` | `create_foreign_datastore()` held the connection from `UnitTestUtil::GetProviderConnectionObject()` — an owned reference — in a raw pointer and never released it, and `insert()` did the same for the `FdoIInsert` and the `FdoIFeatureReader`. A leaked command keeps its AddRef'd connection alive (`FdoRdbmsFeatureCommand`'s constructor adds one), so the connection, its PVC processor and its entire schema/DB graph survived the test; 3 connections, 1.3 MB. All three are `FdoPtr`s now. |
| MySQL | Test code swallowed the exception the provider throws for an unsupported function argument | `Providers/GenericRdbms/Src/UnitTest/Common/FdoExpressionFunctionTest.cpp` | `TestExtractFunction` and `TestExtractToDoubleFunction` assert that `EXTRACT`/`EXTRACTTODOUBLE` reject a string argument, and both wrapped the call in `catch (...) { test_failed = true; }`, losing the `FdoCommandException*` that `FdoRdbmsSelectCommand::Execute` throws (it wraps the underlying `FdoException`). Each of the 4 call sites now catches `FdoException*` first, releases it and still records the failure, leaving the `catch (...)` for CppUnit's own exceptions. |
| MySQL | `SchemaMgrTests::testViews` released its static connection only when the test failed | `Providers/GenericRdbms/Src/UnitTest/Common/SchemaMgrTests.cpp` | The method re-creates its `StaticConnection` half-way through (after dropping the original) and the three `catch` blocks were the only places that deleted it, so a *passing* run leaked the second connection with its MySQL context (`StaticConnection::connect`), schema manager and cached physical schema objects (67 KB). It is now deleted after the catch chain, where the try block's schema-manager locals are already gone. |
| MySQL | `mysql_connect` never closed the client handle when `mysql_real_connect` failed | `Providers/GenericRdbms/Src/MySQL/Driver/connect.cpp` | The failure branch set the error message and returned `RDBI_GENERIC_ERROR` without storing the handle in the connection pool — and without `mysql_close()`-ing the handle `mysql_init()` had just allocated, so every failed connect (bad password, unknown host) leaked the whole client connection state. The sibling "unsupported client/server version" branch already closed it. |
| MySQL | Test helpers did not release AddRef'ing getters and `Create()` results | `Providers/GenericRdbms/Src/UnitTest/Common/SchemaMgrTests.cpp`, `.../Common/FdoConstraintsTest.cpp`, `.../Common/FdoExpressionFunctionTest.cpp`, `.../MySql/MySqlGeometryTests.cpp` | `testGenKeys` re-assigned its static connection without disposing the schema manager first; `TestParser(FdoString*)` dropped the constraint `ParseConstraint` returned; `ExecuteTestExtractToIntFunction`'s expected-error branch dropped the exception; `do_insert_geometry` dropped the `char*` returned by `get_geometry_text()`. Each is now an `FdoPtr` (or a `delete []`), and the static-connection re-creation disposes the manager before the connection. |
| MySQL | Test code dropped the counted references `SmartCast()` returns for the owner and its character set | `Providers/GenericRdbms/Src/UnitTest/MySql/MySqlFdoApplySchemaTest.cpp`, `.../MySql/MySqlSchemaMgrTests.cpp` | `TestCharSize` and `testWideConstraint` read the owner's character-set length as `owner->SmartCast<FdoSmPhMySqlOwner>()->GetCharacterSet()->SmartCast<FdoSmPhMySqlCharacterSet>()->GetCharLen()`. `SmartCast()` AddRefs the object it casts — it exists so the result can be handed straight to an `FdoPtr` — so the inline use left both the owner and the character set with an unowned reference. `FdoSmPhSchemaElement` keeps only a *raw* pointer to its physical schema manager, so the one lost owner reference kept the whole physical schema (databases, owners, tables, columns, cached meta-schema) unreachable-but-alive: LSan reported the owner as the root of its own leak group with ~331 KB hanging off it. Every `SmartCast()` result is held in an `FdoPtr` now. |
| MySQL | `FdoRdbmsMySqlFilterProcessor::HasNativeSupportedFunctionArguments` dropped the arguments collection of every `STDDEV` function it inspected | `Providers/GenericRdbms/Src/MySQL/Fdo/FdoRdbmsMySqlFilterProcessor.cpp` | `FdoFunction::GetArguments()` returns a counted reference, and `(expr.GetArguments()->GetCount() > 1) ? false : true` dereferenced it inline, dropping it — one leaked argument collection per aggregate-function test that reached this check. It is held in an `FdoPtr` now. |
| MySQL | `SmartCast()` results used inline leaked a reference to the physical schema manager | `Providers/GenericRdbms/Src/SchemaMgr/Ph/Cfg/ClassReader.cpp`, `.../SchemaMgr/Ph/Cfg/PropertyReader.cpp`, `Providers/GenericRdbms/Src/ODBC/SchemaMgr/Lp/Schema.cpp` | The same rule as above: `GetManager().p->SmartCast<FdoSmPhGrdMgr>()->ClassifyDbObject(...)` (the config class and property readers) and `GetPhysicalSchema()->SmartCast<FdoSmPhOdbcMgr>()->GetRdbiContext()` used the cast result inline, leaving an unowned reference on the physical schema manager per call and so keeping the whole physical schema graph alive. Each cast is loaded into an `FdoSmPhGrdMgrP`/`FdoSmPhOdbcMgrP` local first. |

| PostGIS | A cursor's previous result was overwritten instead of cleared on re-execution | `Providers/GenericRdbms/Src/PostGis/Driver/execute.c` | `postgis_execute()` assigned `curs->stmt_result = PQexecPrepared(...)` without clearing what was already there. The PVC insert/update handlers keep their cursors cached and run the same prepared statement once per row, so every row but the last leaked a libpq `PGresult` (and everything it holds) — 486/405/180-object records, the largest item in the PostGIS report. `fetch.c` already cleared before re-assigning; `execute.c` now does the same. |
| PostGIS | Two `PQexec` results in `postgis_run_sql` were discarded | `Providers/GenericRdbms/Src/PostGis/Driver/run_sql.c` | The two `(void)PQexec(conn, "COMMIT")` calls that close an open transaction before a DDL statement threw their `PGresult` away, leaking it (plus the `PQgetResult` machinery behind it) once per DDL statement — 58 records, mostly from the schema-manager delete/apply paths. Both results are captured and passed to `postgis_pgresult_clear` now, as every other `PQexec` in the driver already was. |
| PostGIS | The filter processor kept the counted reference `GetGeometry()` returns in a raw pointer | `Providers/GenericRdbms/Src/PostGis/Fdo/FdoRdbmsPostGisFilterProcessor.cpp` | `FdoSpatialCondition::GetGeometry()`/`FdoDistanceCondition::GetGeometry()` return `FDO_SAFE_ADDREF(m_geometry)`, and `ProcessSpatialDistanceCondition` stored that in a raw `FdoGeometryValue*` (`geom = dynamic_cast<...>(spatialFilter->GetGeometry())`), so the test geometry of *every* spatial and distance condition leaked (13 records). Every other provider already holds it in an `FdoPtr`, as does this one now. `geomFgf`, the byte array `FdoGeometryValue::GetGeometry()` AddRefs, was raw too and leaked with it. |
| PostGIS | The constraint grammar stranded the semantic values of every symbol the parser discards on a syntax error | `Utilities/Common/Src/Parse/yyConstraint.y`, `yyConstraint.cpp`, `yyConstraintWin.cpp` | Each node-producing nonterminal's value is an owned reference (created with `Create()`, then AddRef'd into the parse context by `AddNode()`/`AddNodeToDelete()`), and the parser never released its own copy when a syntax error discarded a partially built constraint — which is the *normal* path for the check clauses this provider skips. `%destructor` declarations for the 18 node-producing nonterminals, plus the equivalent destructor in both generated parsers, release it: 6 direct records and the 12 objects below them (888 B in 18 allocations) go, with no new record family. See **Generated parsers** below — the generated files could not be reproduced by today's generators and are therefore hand-patched in step with the `.y`. |
| SQLite | The r8375 spatial-context test dropped the counted references of every `Create()` result and AddRef'ing getter in its insert and describe-schema steps | `Providers/SQLite/Src/UnitTest/SpatialContextTest.cpp` | `TestDefaultSpatialContext` added its two property values as `vals->Add(FdoPropertyValue::Create(...))`, and `Add()` takes its own reference, so the reference `Create()` returned was lost — 40 B each, the report's only 2 **direct** records. The describe-schema step then wrote `schemas->GetItem(0)->GetClasses()->GetItem(L"FeatClass1")`, which drops the counted references of the schema and of its class collection, and parked `((FdoFeatureClass*)cls.p)->GetGeometryProperty()` — which returns `FDO_SAFE_ADDREF(m_geometry)` — in a raw pointer. That last reference is what keeps the leak large rather than small: it points *into* the deep-copied schema graph, so the whole graph goes unreachable-but-alive when the test returns, and every one of its chunks is then reported as an indirect record reachable from another. Together they were the entire report: 5,712 B in 75 allocations (2 direct, 72 indirect), all in this one test. Restoring the two `Add()` calls alone, leaving the describe-schema references dropped, leaves **0 direct records and 62 indirect records (5,184 B)**: the 80 B of property values and the 448 B of geometry-value and string-value records they anchored are gone, while the schema graph, still held by the un-released `GetGeometryProperty()` reference, is not. That is what attributes the 5,184 B residue to the describe-schema references rather than to a reference cycle inside the copied schema. Each result is held in an `FdoPtr` now and the suite reports **0 B**. |
| OGR | `OgrFeatureReader`'s spatial-filter geometry passed the counted reference returned by `FdoGeometryValue::GetGeometry()` inline into `CreateGeometryFromFgf()`, dropping it | `Providers/OGR/Src/Provider/OgrProvider.cpp` | `FdoGeometryValue::GetGeometry()` returns `FDO_SAFE_ADDREF(m_geometry)`. For every spatial condition whose operation is not `EnvelopeIntersects`, the reader built its filter geometry as `m_geomFilter = gf->CreateGeometryFromFgf(((FdoGeometryValue*)(geomExpr.p))->GetGeometry())`, so the reference the getter returned was never released; the byte array behind it — a pooled `FdoByteArray` that `FdoFgfGeometryFactory::GetFgf()` had shared out — stayed alive but unreachable, the suite's only record (184 B, direct). Holding the getter's result in an `FdoPtr<FdoByteArray>` local releases it. |
| ODBC | `FdoConnectionInfoTest`'s `mExpectedFileList` held raw `FileNameDataSet*` and the fixtures that populate it never cleared it | `Providers/GenericRdbms/Src/UnitTest/Common/FdoConnectionInfoTest.cpp` | The container of raw pointers was released only by `ClearFileNameList()`, which `OdbcAccessFdoConnectionInfoTest::SetExpectedFileList()` (and the other providers' equivalents) do not call, so every `AddFileNameToList()` left the `FdoStringP`-holding dataset behind — 40 B per entry, direct. The destructor now calls `ClearFileNameList()`, which releases whatever is still held and is safe to call after an explicit clear. |
| King Oracle | The batch-insert tests added with r8398 handed the row `FdoParameterValueCollection::Create()` returned straight to `FdoBatchParameterValueCollection::Add()` | `Providers/KingOracle/src/KgOraUnitTest/InsertUpdateDeleteTests.cpp` | `Add()` takes a reference of its own and does not consume the caller's, so the reference the test's row factory made (it returned the row with `Detach()`) was never released — 11 direct records of 32 B, one per row of the four `InsertBatch*` tests (3 + 3 + 2 + 3). Each one is the root of its row: the parameter values, their `FdoDataValue`s, the `FdoGeometryValue` and the FGF byte array behind it and the strings are reachable only from it, which is all 121 of the report's other records. The factory now builds the row into an `FdoPtr` and adds it, so the caller's reference is released before it returns. **6,284 B in 132 allocations (11 direct, 121 indirect)** → **0 B**. |
| SQL Server Spatial | `FdoSmPhSqsTable::GetCkeyClause` tested a range constraint's min and max values with the counted getters themselves | `Providers/GenericRdbms/Src/SQLServerSpatial/SchemaMgr/Ph/Table.cpp` | `FdoPropertyValueConstraintRange::GetMinValue()`/`GetMaxValue()` return `FDO_SAFE_ADDREF(...)`, so writing `if ( c->GetMinValue() )` as the guard drops that reference on the floor and then fetches the value a second time into an `FdoPtr`. Every range check constraint therefore retired one reference too few, and the value survived as a *direct* record (the constraint that owned the other reference was freed normally). It accounts for all 62 direct records `FdoConstraintsTest` used to report, across three different allocating paths, because the constraint's min/max is the test's `FdoDataValue::Create` result when no conversion is needed, the parser's `ParseConstraint` value when the parsed type already matches, and `FixDataValueType`'s converted value when it does not. Both values are now fetched once into an `FdoPtr` and tested through it; the PostGIS equivalent already did. `FdoConstraintsTest` 62 direct records -> 0. |
| SQL Server Spatial | The geometry arrays were shrunk to the last batch's row count, stranding the geometries the previous, larger batch had left in the slots being dropped | `Providers/GenericRdbms/Src/SQLServerSpatial/ODBCDriver/geom.c` | `odbcdr_fetch2` calls `odbcdr_geom_setNumRows( ..., rows_in_last_fetch )` after every fetch, which shrinks `geom_list.size` to that batch's row count. `col_list_free_S` releases exactly `j < column->geom_list.size` and the conversion loop releases exactly `j < numRows_I`, so both are correct only while the final batch is the largest. `FdoConnectTest::query` reads a 192-row table 100 rows at a time, so the last batch is 92 rows and slots 92..99 kept the earlier batch's `FdoGeometry` objects with nothing left to release them: 8 `FdoFgfLineString` objects, 640 B, per query. `col_list_setNumRows_S` now takes a `release_geoms` flag (TRUE for `defined_geometries`, FALSE for `bound_geometries`, which never hold FDO geometries) and releases and NULLs every `l_address[j]` above the new size before the array is shrunk; `l_address` is sized for the largest fetch and never reallocated, so those slots are always in bounds. `FdoConnectTest` 1 direct record (640 B in 8 objects) -> 0. |
| SQL Server Spatial | `FdoRdbmsSchemaUtil::FixGeometryVertexOrder` handed the counted reference `FdoFgfGeometryFactory::GetFgf()` returns straight to `FdoGeometryValue::Create()` | `Providers/GenericRdbms/Src/Fdo/Schema/FdoRdbmsSchemaUtil.cpp` | `GetFgf()` returns an AddRef'ed array (for an FGF geometry it is `FDO_SAFE_ADDREF(m_byteArray)`, otherwise a fresh array), and `FdoGeometryValue::SetGeometry()` AddRefs again, so every filter polygon the winding fix reorients retired one reference too few. The array could therefore never return to the geometry factory's byte-array pool; because the pooled ring that owned it is reused, the next `Reset()` grew a different buffer and left the 188-byte one unreachable — the suite's only provider-side **direct** record. The getter's result now lives in an `FdoPtr<FdoByteArray>` local. |
| SQL Server Spatial | `TestExplicitPropertyListGeometryTypes` handed `FdoIdentifier::Create()` straight to `FdoIdentifierCollection::Add()` | `Providers/GenericRdbms/Src/UnitTest/SQLServerSpatial/SqlServerFdoSelectTest.cpp` | `Add()` takes a reference of its own and does not consume the caller's, so the reference `Create()` returned was lost: 64 B **direct**, plus the 44 B hanging off it (the identifier's name buffer and the reader's mapping string, 20 + 20 + 4 B, all indirect). The identifier is built into an `FdoPtr` and added from there; the test-side family is now 0 records. |
| SDF | `SdfSelect::ProcessComputedIdentifiers` created its temporary feature reader with a raw `new` and could then throw before releasing it | `Providers/SDF/Src/Provider/SdfSelect.cpp` | The reader is a probe: it is created to work out the data type of each computed identifier, then released. `FdoExpressionEngine::GetExpressionType()` throws when the type cannot be determined (the fixture that does this asserts the rejection), and that path left the reader - and the class, connection and feature-list references it had taken - stranded, which is the whole SDF residue: 2 readers, 2 connections (of 237 created, 235 disposed), a schema graph and ~55 KB. It is held in an `FdoPtr` now; the two explicit releases became null assignments, which still delete the feature list before it is restored. 237/237 connections, **0 records**. |
| SDF | `SdfConnection::GetSchema` read a fresh copy of the schema out of the file and only then validated the requested schema name, so a describe for a name the file does not hold threw out of the validation with that copy - and its class collection, classes, properties and strings - still referenced. Surfaced as the MapGuide `DescribeSchemaAsXml` report (3,156 B / 30 records, all indirect, so it reads as a cycle when it is a lost reference on a throwing path); the same path leaks 37,816 B / 35 indirect records from the SDF suite's own `HYDRANTSMULTIGEOM.sdf` schema | `Providers/SDF/Src/Provider/SdfConnection.cpp` | The copy is held in an `FdoPtr` while the name is checked and `Detach()`ed on the way out, so the throwing path releases it; the borrowed `m_dbSchema->GetSchema()` result is still returned untouched. `Providers/SDF/Src/UnitTest/SchemaTest.cpp::TestDescribeSchemaInvalidName` exercises it and asserts the connection and its cached schema survive the rejection - verified by reverting the fix, which brings the 35 records back to that suite. |
| Shared (ExpressionEngine) | `FdoExpressionEngineUtilDataReader::GetAggregateClassDef` created the aggregate class with a raw `Create()` and could then throw before returning it | `Utilities/ExpressionEngine/Src/Util/FdoExpressionEngineUtilDataReader.cpp` | `FdoCommonMiscUtil::GetExpressionType()` throws for an aggregate whose arguments do not match the function signature (exactly what a negative fixture feeds it), and the `else` branch throws for an unsupported property type; either way the `FdoFeatureClass::Create()` reference was lost, taking its property collections, its string buffers and its `FdoCommonPropertyIndex` graph with it — 792 B per bad-aggregate command, and the only records the ODBC SQL Server suite reported. The clone is now an `FdoPtr` and the function `Detach()`es it on the way out. |
| SQL Server Spatial | `FdoSchemaTest::DropDatastore`'s unnamed `catch(...)` swallowed the `FdoSchemaException` the destroy-datastore command raises when the datastore is already absent | `Providers/GenericRdbms/Src/UnitTest/Common/FdoSchemaTest.cpp` | This is the *normal* path: `CreateFreshDb()` drops the datastore before creating it, and `FdoSmPhMgr::GetOwner` throws "owner not found" the first time. The catch is deliberately silent, but it has to release what it catches — 40 B **direct** (one exception object per `FdoSchemaTest` fixture that starts from a fresh datastore). The handler is now `catch (FdoException* ex) { FDO_SAFE_RELEASE(ex); }` followed by `catch(...) { }`. |
| Shared (Rdbi + the GenericRdbms test harness) | A save-point name freed only on the error path, a reader test that never released the exceptions it asserted on, and a select test that never disconnected its `StaticConnection` | `Providers/GenericRdbms/Src/Rdbi/tran_sp.c`, `Providers/GenericRdbms/Src/UnitTest/Common/ReaderTest.cpp`, `Providers/GenericRdbms/Src/UnitTest/SQLServerSpatial/SqlServerFdoSelectTest.cpp` | `rdbi_tran_sp` allocated `name` on entry and freed it only under `if (status != RDBI_SUCCESS)` at `the_exit`, so every successful `SAVEPOINT`/`ROLLBACK TO`/`RELEASE` leaked the copy (4 records, 21 B, from `FdoTransactionTest`'s save-point tests); it is now freed unconditionally, which is safe because the two `rdbi_msg_set_S` calls that use it copy the text. `ReaderTest::TestExceptionalCase` asserts on the message of the `FdoCommandException` each failing `Get*()` throws and never released the exception, in all eleven of its catch blocks (5 records, 200 B); each now holds the caught exception in an `FdoPtr`, which also releases it if a `CPPUNIT_ASSERT` in the block throws. `SqlServerFdoSelectTest::TestSpatialGeogValidSpatialOperators` opened a `StaticConnection` and neither closed the `FdoIConnection` nor deleted it, unlike its sibling `TestSpatialGeog` directly above it (1 record, 48 B); it now does both on the normal path and in its `catch ( ... )`. |
| SQL Server Spatial | `FdoSmPhSqsMgr::mSqsReservedDbObjectNames`, a dead class-static `std::map`, was destroyed twice at process exit and held a subtree in the report | `Providers/GenericRdbms/Src/SQLServerSpatial/SchemaMgr/Ph/Mgr.h`, `.../Ph/Mgr.cpp` | It was dead code — `SqsStringMap()`'s whole body is the comment `// No reserved words for SqlServer` and nothing ever calls `IsReserved()` — but a class-static is a global symbol with external linkage, and this one was defined in *two* images at once (the provider DSO and the unit-test executable, which compiles `Mgr.cpp` as well as linking the provider). Its destructor therefore ran once from `__cxa_finalize` and again from `__run_exit_handlers`, which is a double free, and because nothing kept it reachable its nodes counted as leaks between the two. Removing the map, its nested class, its definition and its constructor is behaviour-neutral and clears both: `FdoDatastoreTest` went from **8,384 B in 131 indirect records** to **0 records of either kind**, and `attempting double-free` (visible only with `ASAN_OPTIONS=detect_leaks=0`, since LeakSanitizer `_exit`s before the static destructors run) went from 1 to 0. The sibling providers' reserved-word maps are load-bearing rather than dead, so they are deliberately left alone. |

| SQL Server Spatial (shared `SchemaMgr`) | `FdoSmPhSynonymBaseLoader` shadowed the base class's weak owner back-pointer with a counted `FdoSmPhOwnerP mOwner` | `Utilities/SchemaMgr/Inc/Sm/Ph/SynonymBaseLoader.h`, `.../Src/Sm/Ph/SynonymBaseLoader.cpp` | The owner owns the loader through a raw member it only releases in `~FdoSmPhOwner`, so a counted loader-to-owner reference is an unbreakable two-node cycle: the owner's last *other* reference goes, the loader keeps the owner at 1, the owner's destructor (the only thing that would release the loader) never runs. Nothing is reported as direct because each node keeps the other reachable. Each `LoadSynonyms` call therefore stranded a whole owner - its coordinate-system catalogue, spatial contexts, lock types and cached db objects, 1.84 MB of the SQL Server Spatial suite - and any other suite that loads synonyms carries the same shape (only the SQL Server Spatial suite was measured). The member is gone; `CreateReader()` takes the counted reference from the base's `GetOwner()` into a local `FdoSmPhOwnerP` instead, which is the pattern the base class already documents ("Weak reference since an FdoSmPhOwner can own this object"). SQL Server Spatial 1,746,736 B -> 25,088 B, `SchemaMgrTests` 1,842,864 B -> **0 records**. |
| SQL Server Spatial (shared `SchemaMgr`) | `FdoSmLpPropertyDefinition::mSrcProperty` and `mPrevProperty` held the property a copy was taken from by counted reference | `Utilities/SchemaMgr/Inc/Sm/Lp/PropertyDefinition.h`, `.../Src/Sm/Lp/PropertyDefinition.cpp` | A copy keeps two back-references to its original - the source property and the previous version - and both were `FdoPtr`, so they owned it. For the autogenerated object-property class that `FdoSmLpPropertyMappingConcrete::Setup` keeps in `mpTargetClass`, that closed a four-node cycle nothing could break: wrapper class -> its copy of the object property -> the original property -> the property mapping -> the wrapper class. The wrapper is deliberately in no collection, so no teardown-time sweep could reach it. Both members are now non-owning pointers, which is what a back-reference should be (the class that defines the original owns it), with `Get*Property()` taking its own reference via `FDO_SAFE_ADDREF` for callers that need one. MySQL 24,756 B -> **0**, SQL Server Spatial 25,088 B -> **0**, PostGIS 92,228 B -> 67,336 B (its remaining records are the physical-table lead below, not this cycle). |
| PostGIS (`PostGis/SchemaMgr/Ph/Table`) | `FdoSmPhPostGisTable::mSubDeletedTables` held each dependent table by counted reference, while that dependent's base object held the base table counted | `Providers/GenericRdbms/Src/PostGis/SchemaMgr/Ph/Table.h`, `.../Ph/Table.cpp` | `SetElementState(Deleted)` records the table in each base table's `mSubDeletedTables` so the dependents are dropped first. That is a *cache of dependents kept on the owning side*, so a counted reference there closes `base table -> (list) dependent -> (mBaseObjects) base object -> (mDbObject) base table`. Clearing the list in `CommitChildren()` handled the normal drop, but PostGIS drops a whole schema with one statement, so `CommitChildren()` never runs on the destroy-schema path and the pair survives: 7 lists, 8 dependent tables, 8 base objects and 6 base tables, with their columns, constraints and `FdoSmError` collections — the last 67,336 B of the suite. The list is now a `std::vector<FdoSmPhDbObject*>` of weak references (the owner's db object cache owns every table, and the list is only read during commit), with a duplicate guard because `SetElementState` can visit a dependent twice. PostGIS 67,336 B -> **0 records**, and with it every FDO suite now reports none. |
| ODBC | The reserved-word map, a class-static `std::map`, was destroyed twice at process exit | `Providers/GenericRdbms/Src/ODBC/SchemaMgr/Ph/Mgr.h`, `.../Ph/Mgr.cpp` | Same shape as the SQL Server Spatial one, but this map is live — `FdoSmPhOdbcMgr::IsDbObjectNameReserved()` consults it — so it could not simply be removed. It is now a function-local static inside that method: initialised once, with one destructor registration, so the second `__cxa_finalize`/`__run_exit_handlers` pass has nothing left to destroy. Found when the SQL Server fixtures first ran on Linux; it is invisible under a normal Debug run because LeakSanitizer exits before the static destructors. |
## What the class-cycle collector removes, and what it leaves

The `FdoClassDefinition` cycle collector in `FdoClassCollection` (see the measured result in
[docs/fdo-core-memory-leaks.md](./fdo-core-memory-leaks.md)) runs at `FdoClassCollection` teardown, so it
only helps a suite where a schema's class collection is actually destroyed. A suite that leaks a whole
*connection* keeps its schema manager, its class collections and every class in them alive, so the
collector cannot reach them. Measuring all the suites in one sweep separates the two populations:

| Suite | Before | After | What closed it, and what is left |
|---|---|---|---|
| FDO Core | 220,980 B (50 indirect) | **0 B** | class-cycle collector |
| ODBC SQL Server | 792 B (9 indirect) | **0 B** | the aggregate factory |
| SDF | 55,925 B (348 indirect) | **0 B** | the temp-reader fix |
| SQLite, OGR, GDAL, SHP, King Oracle | 0 B | 0 B | — |
| MySQL | 46,236 B (318 indirect) | **0 B** | collector, then the property back-reference fix (the `FdoApplySchemaTest` cycle it closed was the last of it) |
| SQL Server Spatial | 1,889,040 B (1,539 indirect) | **0 B** | collector, the table-dependency fix, the synonym-loader cycle (1.72 MB) and then the property back-reference fix — see below |
| PostGIS | 105,212 B (388 indirect) | **0 B** | table-dependency fix, then the property back-reference fix, then the weak sub-deleted list — see below |

The MySQL, SQL Server Spatial and PostGIS residues were anchored in a schema manager rather than in a
class collection, so the collector could not reach them. Attributing each record to the CppUnit method in
its stack (AGENTS.md § "Reading the report") localised all three without re-running anything, and counting
live objects and containers one layer at a time took it from there. **All three are now closed, and every
FDO suite reports zero records of either kind** (FDO Core `OK (130)`, SDF `OK (122)`, SQLite `OK (96)`,
OGR `OK (58)`, GDAL `OK (68)`, SHP `OK (138)`, ODBC SQL Server `OK (87)`, ODBC Access `OK (35)`, PostGIS
`OK (140)`, MySQL `OK (249)`, SQL Server Spatial `OK (290)`; King Oracle `OK (42)` was measured earlier
and is unaffected by these changes). The paths that got there:

- **The circular-object-property cycle (fixed).** Every PostGIS record and 97 of the 98 MySQL records
  attributed to `FdoApplySchemaTest` (`TestSchema`, `TestNoMeta`, `ApplyNoMetaSuccess`,
  `CreateErrorSchema`, `ModErrors`); no other registry in either suite reported anything, and
  `PostGis … FdoApplySchemaTest` reproduced the whole 92,228 B in about a minute. Counting creation
  against destruction layer by layer left exactly one survivor at each of three adjacent levels:

  | Layer | Created | Destroyed | Alive |
  |---|---|---|---|
  | `FdoSmLpClassBase` | 3,269 | 3,268 | **1** (`Circular Op.op1`, `rc == 1`) |
  | `FdoSmLpPropertyMappingDefinition` | 1,407 | 1,406 | **1** |
  | `FdoSmLpObjectPropertyDefinition` | 1,787 | 1,785 | **2** |

  The surviving class's creation stack named the fixture and the path: `ApplySchema` ->
  `FdoSmLpSchemaCollection::Errors2Exception` -> `FdoSmLpClassBase::Errors2Exception` ->
  `FdoSmLpObjectPropertyDefinition::Errors2Exception` -> `Finalize` -> `SetConcreteMapping` ->
  `NewPropertyMappingConcrete` -> `FdoSmLpGrdPropertyMappingConcrete` -> `NewClass` ->
  `FdoSmLpObjectPropertyClass` — the *autogenerated* object-property wrapper class, created while
  reporting an error. Following the survivors' counted members gave the cycle, with each node's measured
  reference count (a masked address registry, so the tracing was not itself a root):

  | Node | Object | rc | Counted edge it held |
  |---|---|---|---|
  | W | the autogenerated `FdoSmLpObjectPropertyClass` (`Circular Op.op1`) | 1 | its property collection -> P |
  | P | the wrapper's own copy of the object property `op1` | 1 | `mSrcProperty` **and** `mPrevProperty` -> Q (2 refs) |
  | Q | the real class's object property `op1` | 2 | `mpMappingDefinition` -> M |
  | M | the `FdoSmLpGrdPropertyMappingConcrete` whose `mpTargetClass` is W | 1 | `mpTargetClass` -> W |

  W -> P -> Q -> M -> W is rootless and unreachable from any collection: W is deliberately never added
  to the schema's class collection, M's only counted owner was Q, Q's only counted owner was P, and P's
  only counted owner was W's property collection — so the `FdoClassCollection` collector (or any
  `FdoSmLpClassCollection` equivalent) had no entry point. The ownership that closed it was the copy's
  two back-references, which is exactly what this codebase's rule says must not be counted, so they are
  now non-owning (see the fix table above). Measured afterwards: `FdoSmLpClassBase` 3,269/3,269,
  `FdoSmLpPropertyMappingDefinition` 1,407/1,407, `FdoSmLpObjectPropertyDefinition` 1,787/1,787 — no
  survivors at any level, MySQL and SQL Server Spatial at **0 records**, and PostGIS down to the separate
  defect below.
- **PostGIS's last 67,336 B was a second physical-table cycle, on the destroy-schema path (fixed).**
  With the Lp layer clean, 14 `FdoSmPhDbObject`s and 8 `FdoSmPhBaseObject`s still survived — the
  concrete-table inheritance pairs of the Acad/Electric/Land schemas (`public.acdb3dpolyline` ->
  `public.acdbentity`, `Acad.Polyline` -> `Acad.Entity`, …). Each table sat at `rc == 1` with every
  traced `AddRef`/`Release` balanced (319 each for `public.acdb3dpolyline`) and there were no direct
  records, so the "one reference remains, held by an uninstrumented class" reading was the right one —
  but the holder was not in the reader chain the creation stacks suggested
  (`LoadClasses` -> `CreateClassReader` -> `MtClassReader` -> `CachePhysical` -> `CacheDbObject` ->
  `NewTable`). Counting the containers did it in one step: **7 `FdoSmPhDbObjectCollection`s also
  survived**, each with one or two of the dependent tables in it, and their creation stacks named
  `FdoSmPhPostGisTable::GetSubDeletedTables()` from `SetElementState(Deleted)` under
  `FdoRdbmsDestroySchemaCommand::Execute`. So the cycle was
  `base table -> mSubDeletedTables -> dependent -> mBaseObjects -> base object -> mDbObject -> base
  table`, and the dependents' `rc == 1` was simply the list's reference. It survived because
  `CommitChildren()` — where the list is cleared — never runs when PostGIS drops a whole schema in one
  statement. Making the list weak (see the fix table) removed the last 67,336 B.

- **SQL Server Spatial: one two-node cycle, found and fixed.** The whole residue reproduces from one
  registry — `./UnitTestSQLServerSpatial initfiletest=.../SqlServerSpatialInit.txt SchemaMgrTests`
  reports `OK (10)` and 1,842,864 B in 20,774 allocations in about a minute and a half, against ten
  minutes for the full suite, so this is the fast loop for the family. Inside it, `FdoSmLpClassBase`
  and `FdoSmLpPropertyDefinition` balance (364/364 and 1,942/1,942) and so does `FdoSmPhMgr` (85/85),
  which rules the logical layer and the managers out; what survived was **eight `FdoSmPhOwner`
  objects** — four `fdo_root_schema_mgr`, four `fdo_root_schema_mgr_f` — each at reference count 1,
  created from `SqlServerSchemaMgrTests::testSynonyms`. Their members were the report's families (the
  coordinate-system catalogue, the spatial contexts, the lock types, the cached db objects). The
  counted back-pointer in `FdoSmPhSynonymBaseLoader` is that cycle and it is fixed (see the table
  above): the same registry is now **0 records of either kind**, and the property back-reference fix
  then cleared the `FdoApplySchemaTest` residue, so the suite reports nothing at all. Two things this search taught are recorded in
  [AGENTS.md](../AGENTS.md): a tracing registry of object addresses is itself a root (mask the
  addresses, or the leak you are measuring disappears), and an owning raw member plus a counted
  back-pointer is a cycle that no collection-level collector can reach.
A measurement to keep in mind:

- **SDF's residue was one orphaned connection, and the connection was a symptom.** Instrumenting
  `SdfConnection::Create`/`Dispose` found 2 survivors out of 237, and both were held by a
  `SdfSimpleFeatureReader` that `SdfSelect::ProcessComputedIdentifiers` stranded on its exception path
  (see the table above). The fixture that triggers it is a *negative* one, which is why the suite is
  green while the graph leaks.
- **OGR's "0 records" depends on which copy of the provider the suite loads.** When the run resolves
  `OSGeo.OGR.4.2` through the **installed** registry, it reports one 56-byte direct record:
  `StaticInit::StaticInit` in `OgrProvider.cpp` allocating `ProjConverter`, whose destructor only runs
  at process exit — after LeakSanitizer's check (the deferred-static-destructor case in
  [AGENTS.md](../AGENTS.md) § "#965"). The cause is a *second* DSO: the test binary links the build-tree
  `libOGRProvider`, and the installed registry then `dlopen`s `/usr/local/fdo-4.2.0/lib64/libOGRProvider.so`
  on top of it. Only the build-tree copy is closed during teardown — `LD_DEBUG=files` shows the extra
  handle going `direct_opencount=0`, then `calling fini`, which runs its `~StaticInit` — so the installed
  copy's `~StaticInit`, and therefore `delete ProjConverter`, is deferred to `_dl_fini` and reported.
  Resolving through the build tree's own `providers.xml` (the one next to the test binary, which is what
  `FdoRegistryUtility::GetFileName()` finds through its executable-directory probe) loads a single DSO
  and the record disappears; measured both ways on 2026-11-04, `OK (58)` and 0 records in each direction.
  Do not attribute it to `LD_LIBRARY_PATH` alone: with `/usr/local/fdo-4.2.0/lib64` on the path the
  *installed* provider becomes the binary's `DT_NEEDED` copy, only one DSO is loaded, and there is no
  record either.
- **SDF's 45-byte record is the fixture's own state, not a code change.** `ExtendedSelectTest::CreateSDF_SPchars()`
  pre-deletes the datastore whose name is built from the special-character file name
  (`../../TestData/…,re.sdf`) and expects that delete to fail; `SdfDeleteDataStore::Execute()`
  builds the `mbsName` buffer and then throws on the failed `fopen` without releasing it, so the record
  appears on a **clean** `TestData` tree and not on a re-run (the test leaves that file behind). Measured
  both ways: `OK (122)` with no records when the file exists, `OK (122)` with the 45 B record when it does
  not, independently of which registry the provider was resolved through.

## Status

| Suite | Log | Before | After |
|---|---|---|---|
| GDAL | `artifacts/Debug/test-logs/GDAL_unit_test_log.txt` | 28,380 B in 68 allocations | 0 B |
| SHP | `artifacts/Debug/test-logs/Shp_unit_test_log.txt` | 617,880 B in 9,783 allocations | 0 B |
| SDF | `artifacts/Debug/test-logs/Sdf_unit_test_log.txt` | 170,243 B in 2,760 allocations | **0 B**; a *clean* `TestData` tree then reported one 45-byte direct record from `SdfDeleteDataStore::Execute()`'s missing-file throw (see the table above), which is now fixed, so both a clean and a re-used tree measure `OK (122)` with no records |
| SQLite | `artifacts/Debug/test-logs/SQLite_unit_test_log.txt` | 0 B in this pass; 5,712 B in 75 allocations (2 direct records) after r8375 added the "Default" spatial-context test | 0 B |
| WFS | `artifacts/Debug/test-logs/Wfs_unit_test_log.txt` | 82,112 B in 938 allocations (3 direct) | 0 B direct; 64,564 B in 758 indirect |
| WMS | `artifacts/Debug/test-logs/Wms_unit_test_log.txt` | 145,128 B in 1,426 allocations (7 direct) | 0 B; the `GetMap` path later reported `OK (38)` with 1,056 B in 10 indirect allocations, all removed by the `FdoWmsFeatureReader` reference fix above, so the suite now runs `OK (38)` with no records |
| OGR | `artifacts/Debug/test-logs/OGR_unit_test_log.txt` | 184 B in 1 allocation (1 direct record) | 0 B |
| King Oracle | (opt-in suite, run against the `dbs` compose Oracle) | 408 B in 4 allocations (2 direct), then 6,284 B in 132 allocations (11 direct records) after r8398 added the batch-insert tests | 0 B |
| PostGIS | `artifacts/Debug/test-logs/PostGis_unit_test_log.txt` | 1,930,054 B in 15,841 allocations (730 direct records) | **0 records of either kind** — the table-dependency fix, the property back-reference fix and the weak sub-deleted list removed it in three steps (105,212 -> 92,228 -> 67,336 -> 0) |
| MySQL | `artifacts/Debug/test-logs/MySql_unit_test_log.txt` | 10,068,363 B in 261,631 allocations (356 direct records) | **0 records of either kind** — the class-cycle collector removed the schema graphs the ten leaked connections had been holding, and the property back-reference fix removed the `FdoApplySchemaTest` cycle that was left |
| SQL Server Spatial | `artifacts/Debug/test-logs/SqlServerSpatial_unit_test_log.txt` (needs the `dbs` compose `mssql_cs` on 1434 and `msodbcsql18`; `run_fdo_tests.sh --with-sqlserver-init`; drop the `fdo_*` datastores first or the fixtures fail in `setUp`) | `OK (288)`, but 1,913,541 B in 21,486 allocations with **75 direct records** (1,626 indirect); the one `attempting double-free` and the `FdoDatastoreTest` 8,384 B of indirect records were the earlier pass's starting point | that pass: `OK (288)`, **0 direct records**; 1,889,108 B in 21,255 allocations (1,539 indirect). At 290 fixtures the direct count moved to 3 (292 B, all test-side); all three are fixed, the class-cycle collector then took the indirect total to `OK (290)`, **0 direct records**, 1,746,736 B in 19,888 allocations (1,312 indirect), the synonym-loader cycle took the next 1.72 MB, and the property back-reference fix took the last 25,088 B: `OK (290)`, **0 records of either kind** |

| ODBC (SQL Server fixtures) | `artifacts/Debug/test-logs/OdbcSqlServer_unit_test_log.txt` (needs the `dbs` compose `mssql_cs` on 1434 and `msodbcsql18`; `run_fdo_tests.sh --with-odbc-sqlserver`) | not run before this pass — the fixtures were Windows-only | `OK (87)`, **0 records**: the 792 B / 9 indirect records it used to report were all the aggregate class the factory above lost |
| ODBC (Access fixtures) | `artifacts/Debug/test-logs/OdbcAccess_unit_test_log.txt` (needs `odbc-mdbtools`; `run_fdo_tests.sh --with-odbc-access`) | not run before this pass — the fixtures were Windows-only | `OK (35)`; **0 records**. The 1 direct record (26,144 B) it first reported was in part a real FDO leak — the column probe sent mdbtools a constant `where 1 = 2` predicate, and mdbtools leaks a glib chunk per `WHERE` it evaluates (168 leaked allocations -> 92 once the probe stopped doing that) — and in part the driver's own per-query leak, which `templates/scripts/container/lsan/odbc-mdbtools.supp` suppresses. See [docs/odbc-linux-support.md](./odbc-linux-support.md#mdbtools-leaks-a-chunk-per-filtered-query) |
Suite results are green: GDAL `OK (66 tests)`, OGR `OK (58)`, SHP `OK (138)`, SDF `OK (120)`,
SQLite `OK (95)`, King Oracle `OK (39)` (opt-in, needs the `dbs` compose Oracle), MySQL `OK (249)`
(needs the `dbs` compose MySQL 5.6), PostGIS `OK (140)` (needs the `dbs` compose PostGIS), SQL Server
Spatial `OK (290)`, ODBC SQL Server `OK (87)`, ODBC Access `OK (35)`, and
FDO Core
`OK (129)` still reports the 220,980 B of documented
`FdoClassDefinition` reference cycles described in the FDO Core note. The WFS suite is opt-in
(`run_fdo_tests.sh --with-wfs`) because it queries live public WFS servers, and it is *not* green:
`Run: 6   Failure total: 4`, with the failures being assertions on server-supplied capabilities and
schema counts (and unreachable hosts) rather than on the provider's own behaviour. Because of that its
figures are a lower bound — the paths that ran are the ones the reachable servers exercise.

The ownership fixes were verified suite by suite, in-container first and then through the harness. The
final full run (`run_fdo_tests.sh` with the MySQL, PostGIS, SQL Server Spatial + perf, ODBC SQL Server and
ODBC Access options) reports **every suite passed with no LeakSanitizer report at all** — FDO Core,
SDF, SQLite, OGR, GDAL, SHP, ODBC SQL Server, ODBC Access, PostGIS, MySQL and SQL Server Spatial. The
intermediate states quoted in the tables above (`25,088` after the synonym-loader fix, `67,336` after the
property back-reference one) are the steps, not the result.

SQL Server Spatial used to be in the same position for a different reason — its suite was not green
(`Run: 288   Failure total: 8`, the geography cluster documented in
`sqlserver-spatial-linux-support.md`), which made its whole-suite figure a lower bound. That pass made
the suite green (`OK (288)`) and removed its direct records: 75 before, 0 after. The 1,539 indirect
records it left are the same families the other RDBMS suites carry (schema-document graphs reachable
from `FdoStringP::AllocateBuffer`/`operator new`, mostly through `SqlServerSchemaMgrTests::testSynonyms`
and `UnitTestUtil::ExportDb`), and the signature-by-signature comparison of the before and after runs
removed 68 record signatures and added none.

The suite has since grown to 290 fixtures (`TestExplicitPropertyListGeometryTypes`, r8415;
`TestSpatialGeogWinding`, the winding fix in `sqlserver-spatial-linux-support.md`), and that growth
moved the direct count rather than adding provider defects: a re-run on a clean `mssql_cs`
(2026-10-26) reported `OK (290)` with **3 direct records, 292 B, all allocating in test code** —
`TestSpatialGeog`'s `CreateLinearRing` (which is really the `FixGeometryVertexOrder` reference, see
below), `TestExplicitPropertyListGeometryTypes`' `FdoIdentifier::Create`, and the `FdoSchemaException`
from the negative `DropDatastore` path in `FdoSchemaTest` — plus 1,543 indirect records (1,889,844 B
in 21,259 allocations). All three are fixed: the same suite, on a datastore-free `mssql_cs`, reports `OK (290)` with **0
direct records**, and with the class-cycle collector applied its indirect total falls to 1,312 records
(1,746,736 B in 19,888 allocations) because the class graphs held by the leaked connections are now
collectable. The largest indirect family is `FdoSmPhSqsOwner::LoadExtendedCoordinateSystems()`
(~618 KB), which is new only because the extended coordinate system catalogue now loads at all.

Every suite that does not need a live public server now reports **no records of either kind** — FDO Core,
SDF, SHP, SQLite, GDAL, OGR, MySQL, PostGIS, ODBC SQL Server, ODBC Access and SQL Server Spatial. What
follows records the state before those fixes, as the evidence for them: the SDF indirect total was what
remained of the two `SdfConnection` graphs the suite left behind, its largest contributors being the
connection's SQLite database (`SdfConnection::InitDatabases`, `sqlite3GenericMalloc`, the
property-index hashtable nodes), the `FdoClassDefinition` graphs reachable from it
(`FdoDataPropertyDefinition`, `FdoFeatureClass`, the schema-element attributes) and their string
buffers — all of which the temp-reader fix removed. The WFS indirect leaks are the same
`FdoClassDefinition` graphs — every remaining record allocates beneath
`FdoXmlReaderXrcs::startElement` → `FdoClassDefinition::XmlStartElement` → `Fdo...::Create()` while
the DescribeFeatureType/DescribeSchema tests read a schema, with no WFS frame in the chain at all, so
they are the FDO XML/schema layer's cycles rather than a WFS ownership bug. As with FDO Core,
breaking that needs a semantic change (weakening the connection-to-reader strong references) rather
than a reference-count fix, so it is recorded here rather than fixed in this pass.

The WMS leftovers turned out to be a WMS ownership bug one level up rather than a cycle in the FDO XML
layer: `FdoWmsConnection::FindLayer` (the lookup that the style/CRS-name/select/spatial-extents
commands all go through) leaked one reference per recursion level on the layer it found, so a layer
that had been looked up could no longer be freed once the capabilities tree was released, and it kept
its whole subtree alive. Finding it needed temporary instrumentation — reference tracing on
`FdoWmsLayer::AddRef`/`Release`, a registry of live layers dumped at every lifecycle point
(connection, metadata, capabilities destructors and `atexit`), and destructor tracing — because the
leak report alone says only that the surviving chunks point at each other. The measurements showed the
parse-time tree healthy (all 16 layers at refcount 1, freed by the capabilities destructor) and the
same layers at refcount 3 after the commands had run: one reference for the collection that owns them
and one per level of the `FindLayer` recursion that had found them.

The MySQL suite was the largest single report (10,068,363 B in 261,631 allocations) and, unlike the
others, no single fix carried it: the 4.2 MB `FdoRdbmsPvcInsertHandler` slot leak, the aggregate-select
list and the test-code ownership fixes took it to 5,966,935 B, and what was left was a *per-connection*
graph repeated ten times over — ten copies of the whole deep-copied standard-functions graph
(15,620 `FdoArgumentDefinition` objects), ten schema managers and ten sets of MySQL client handles,
with no connection record anywhere in the report because the leaked chunk was reachable from another
leaked chunk. The suite's multi-thread test was the way in: it prints the result of its final
`Release()` (the FDO `Release()` returns the new reference count), all ten connections came back as
`1` instead of `0`, and a temporary `AddRef`/`Release` override on `FdoRdbmsConnection` that printed a
backtrace per call showed the unmatched reference coming from
`FdoRdbmsMysqlFilterCapabilities::FdoRdbmsMysqlFilterCapabilities(FdoRdbmsMySqlConnection*)` — the
filter capabilities' constructor AddRef'ing the connection that owns it, i.e. a cycle. Making that
back-pointer non-owning emptied that graph out.

What was then left (332,594 B in 3,405 allocations) still named a *root* the report could not explain:
17 records of which only 9 were direct — one `FdoSmPhMySqlOwner`, two `FdoSmPhCharacterSet`s and six
`FdoExpressionCollection`s — with the other ~331 KB hanging off them. The giveaway was that a
`FdoSmPhOwner` can never own its physical schema manager, yet the physical schema manager's own
members (the 262 reserved-word `std::map` nodes of two `FdoSmPhGrdMgr` instances, the databases, the
tables and 59 columns) were all *below* that owner in the leak graph. It could only be there through
`FdoSmPhSchemaElement`'s **raw** `mpManager` back-pointer, which LeakSanitizer follows like any other
pointer: the owner was genuinely unreachable (a lost reference) while everything it *pointed at* was
still alive. The lost reference was one call in each of two tests —
`owner->SmartCast<FdoSmPhMySqlOwner>()->GetCharacterSet()->SmartCast<FdoSmPhMySqlCharacterSet>()->GetCharLen()`
— because `SmartCast()` returns a counted reference that the caller must hand to an `FdoPtr`, and
using it inline drops it. Holding each result in an `FdoPtr`, plus the same fix for
`FdoFunction::GetArguments()` in `FdoRdbmsMySqlFilterProcessor` and the inline `SmartCast()` casts in
the config readers, took the report to **0 direct leaks**: 46,236 B in 491 allocations.

That remainder is a rootless reference cycle rather than a lost reference — with no *direct* record
left, every surviving chunk is pointed at by another surviving chunk and LeakSanitizer can only
attribute them to each other (the same shape as the SDF and WFS residues). Its records are all
allocated in the suite's deliberate-error paths: the circular base-class/association tests
(`FdoAssociationSchemaTest::TestCreate`, reached through the association insert and select tests) and
`FdoApplySchemaTest::CreateErrorSchema`. They are the logical class and property definitions, their
FDO-level counterparts and the errors collected against them
(`FdoSmLpObjectPropertyDefinition::AddReferenceLoopError` → `FdoSmError` → `FdoSchemaException`).
Breaking that needs the error/association ownership in the schema manager to change — the same kind of
semantic change the FDO Core, SDF and WFS cycles need — so it is recorded here rather than fixed in
this pass. No connection, MySQL client handle or PVC processor is in the report, and the suite that
used to leave every one of its connections behind in the multi-thread test now releases all 30 of them
to zero references.

The PostGIS report was the second largest (1,930,054 B in 15,841 allocations, 730 direct records) and
it had the same character as the MySQL one: a handful of ownership bugs repeated across many cursors
and commands. Literally reusing the MySQL fixes helped — and one of them had already been applied to
the shared GenericRdbms PVC handler, which removed 284 of the 730 direct records (184 KB) before any
PostGIS-specific work started. The rest was three leaks in the provider and its driver:

  * the driver's `postgis_execute()` overwrote `curs->stmt_result` on re-execution without clearing
    the previous result, which the cached PVC insert/update cursors do once per row (the 778 KB
    `PQmakeEmptyPGresult` family);
  * `postgis_run_sql()` threw away the two `PQexec(conn, "COMMIT")` results that close a transaction
    before DDL (58 records);
  * `FdoRdbmsPostGisFilterProcessor::ProcessSpatialDistanceCondition` kept the counted reference
    `GetGeometry()` returns in a raw pointer, leaking the test geometry of every spatial and distance
    condition (13 records).

That took the report to 106,100 B in 960 allocations with **6 direct records (288 B)**. Those 6 are now
fixed as well, which leaves one family:

  * The 6 direct records were 3 `FdoIdentifier`s and 3 `FdoDataValueCollection`s allocated by
    `yyConstraint.y` while parsing a check clause that turns out **not** to be a constraint the parser
    understands — which the PostGIS constraint reader treats as normal (`// Silently skip the
    unsupported constraints`). Tracing `FdoIdentifier::AddRef`/`Release` showed each leaked object
    with exactly two events: the collection's `AddRef` from `FdoCommonParse::AddNode`, and one
    `Release` from `FdoCommonParse::Abort()` → `m_nodes->Clear()`. The grammar's *own* reference (the
    `$$` of the reduction that created it) was never released, because on a syntax error the
    reductions of the enclosing rules never run, so their `FDO_SAFE_RELEASE($1)` cleanup never
    happens. That is the leak `Abort()`'s commented-out release loop was trying to fix; releasing
    twice there over-releases nodes whose grammar reference *was* consumed before the error, and
    releasing "down to one reference" corrupts nodes that are also reachable from another discarded
    node, so neither can be done safely from `Abort()`. The fix is the one the generator has for
    exactly this: `%destructor` declarations in `yyConstraint.y` for the 18 node-producing
    nonterminals, with the equivalent destructor code added to both generated parsers
    (`yyConstraint.cpp` for byacc, `yyConstraintWin.cpp` for bison). It removes the 6 direct records
    and the 12 objects below them (the collections' own `FdoDataValue`s and the identifiers' name
    buffers): 888 B in 18 allocations. See **Generated parsers** below for why the generated files
    had to be touched by hand rather than regenerated.
  * The 105,212 B (388 records) of indirect records are the schema-error cycle the MySQL note
    describes (`FdoSmLpClassBase::Errors2Exception` → `FdoSmError` → `FdoSchemaException` →
    `FdoSmErrorCollection`, reachable from the shared `FdoApplySchemaTest` delete/error tests), which
    needs the same ownership change in the schema manager. Every one of those records is byte-for-byte
    what it was before the parser fix — the fix added no new record family.

## Generated parsers: the `.y` is the input, but the generated file is what compiles

`Utilities/Common/Src/Parse/yyConstraint.y`, `Fdo/Unmanaged/Src/Fdo/Parse/yy{Filter,Expression}.y` and
`Fdo/Unmanaged/Src/Geometry/Parse/yyFgft.y` are the grammar inputs. `build_parse.sh` (Linux) and
`build_parse.bat` (Windows) run the generator and the `script*` sed pipelines that rename the symbols
into the `fdo_constraint_yy*` namespace and move the parser's globals into the shared `FdoCommonParse`
context — but the **generated `yy*.cpp` is what is checked into SVN and compiled**, and the checked-in
copies are old enough that today's generators no longer reproduce them:

- The Linux copies (`yyConstraint.cpp`, `yyFilter.cpp`, `yyExpression.cpp`) are **byacc 1.9**
  (FreeBSD yacc) output — `YYBYACC 1`, `yyrcsid[] = "$FreeBSD: ... skeleton.c,v 1.28 ..."`.
  `byacc 2.0` (Ubuntu 22.04's `byacc`) emits a different 1,9xx-line skeleton with `YYBTYACC`,
  different stack handling and new globals that the sed pipeline does not rewrite; GNU bison (the
  container's `/usr/bin/yacc` is bison 3.8 in yacc mode) differs far more. Regenerating with either
  would replace ~1,000 lines of a parser compiled into every provider.
- The Windows copies (`yy*Win.cpp`) are **GNU Bison 1.875** output, and `FdoCommon.vcproj` carries a
  custom build step that regenerates `yyConstraintWin.cpp` with whatever `bison` is on the local
  `PATH`, so on that side the `.y` is authoritative for a regenerating build.
- `build_parse.sh` also writes the generated header to `Src/Parse/`, while the checked-in header lives
  in `Inc/Parse/yyConstraint.h` (where `Parse.h` includes it from), so even its output paths no longer
  match the tree.

The practical rule: **change the `.y` (it records the intent, and it is what a Windows regeneration
consumes) and then make the equivalent change in both generated parsers by hand**, exactly as was done
for the `%destructor` work above. Table numbering is the thing to be careful with — the destructor
cases are keyed by the generator's symbol numbers, which differ between the two variants (`314`-`331`
for the byacc file, `65`-`82` for the bison file, where the bison numbering comes from its `yytname`
and the byacc one from a `yystos[state]` table that had to be added because byacc 1.9 does not emit
one). Both sets of numbers are only valid while the grammar's symbol set and order are unchanged, so
they carry the symbol names as comments.
