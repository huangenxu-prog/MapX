#!/usr/bin/env python3
"""Add a native MapLibre Overture data test pack to pinned CarMaps upstream."""
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
release = "2026-11-18.0"
base = f"https://overturemaps-extras-us-west-2.s3.us-west-2.amazonaws.com/tiles/{release}/"
credit = '<a href="https://docs.overturemaps.org/attribution/">© OpenStreetMap contributors, Overture Maps Foundation</a>'
themes = ["base", "transportation", "buildings", "divisions", "places"]
sources = {t: {"type":"vector", "url":f"pmtiles://{base}{t}.pmtiles", "attribution":credit} for t in themes}
layers = [{"id":"background","type":"background","paint":{"background-color":"#EDECE6"}}]

def add(id, kind, source, layer, paint, minzoom=0, filter=None, layout=None):
    obj = {"id":id,"type":kind,"source":source,"source-layer":layer,"minzoom":minzoom,"paint":paint}
    if filter is not None: obj["filter"] = filter
    if layout is not None: obj["layout"] = layout
    layers.append(obj)

def classes(values):
    return ["match",["get","class"],values,True,False]

def width(a,b,c):
    return ["interpolate",["exponential",1.4],["zoom"],6,a,12,b,18,c]

polygon = ["==",["geometry-type"],"Polygon"]
line = ["==",["geometry-type"],"LineString"]
point = ["==",["geometry-type"],"Point"]
add("land","fill","base","land",{"fill-color":"#EDECE6"},filter=polygon)
add("forest","fill","base","land_cover",{"fill-color":"#BBD5BB"},8,
    ["match",["get","subtype"],["forest","shrub","grass","crop","wetland"],True,False])
add("park","fill","base","land_use",{"fill-color":"#B5D8B0"},10,
    classes(["park","national_park","garden","golf_course","playground","recreation_ground"]))
add("water","fill","base","water",{"fill-color":"#9BC8E8"},filter=polygon)
add("water-line","line","base","water",{"line-color":"#9BC8E8","line-width":width(.3,1,6)},8,line)
add("building","fill","buildings","building",{"fill-color":"#C9C5BD","fill-outline-color":"#A6A098","fill-opacity":0.85},13,polygon)
add("building-part","fill","buildings","building_part",{"fill-color":"#C9C5BD","fill-outline-color":"#A6A098"},15,polygon)
road_groups = [
    ("path", ["pedestrian","footway","path","track","cycleway","bridleway","steps"], "#C0BCAF",14,.2,.7,3),
    ("minor", ["residential","living_street","service","unclassified","unknown"], "#FFFFFF",11,.3,1.5,13),
    ("secondary", ["secondary","tertiary"], "#FFF7DC",8,.4,2,19),
    ("primary", ["primary"], "#FFE3A6",6,.5,3,24),
    ("motorway", ["motorway","trunk"], "#FFD080",5,.7,4,28),
]
all_classes = [v for g in road_groups for v in g[1]]
road = ["==",["get","subtype"],"road"]
layout = {"line-join":"round","line-cap":"round"}
# Other road classes should still be visible; avoid silently losing roads.
add("road-other","line","transportation","segment",{"line-color":"#FFFFFF","line-width":width(.3,1,8)},12,
    ["all",line,road,["!",classes(all_classes)]],layout)
for id, cls, color, z, a,b,c in road_groups:
    f = ["all",line,road,classes(cls)]
    add(f"road-{id}-casing","line","transportation","segment",{"line-color":"#B9B4A8","line-width":width(a+0.2,b+0.6,c+2)},z,f,layout)
    add(f"road-{id}","line","transportation","segment",{"line-color":color,"line-width":width(a,b,c)},z,f,layout)
add("rail","line","transportation","segment",{"line-color":"#898983","line-width":width(.3,1,3),"line-dasharray":[3,2]},11,["==",["get","subtype"],"rail"])
name = ["coalesce",["get","@name"],["get","name"],""]
labelpaint = {"text-color":"#343A40","text-halo-color":"#F8F7F2","text-halo-width":1.3}
def label(id, source, layer, z, size, filter=None, extra=None, bold=False):
    ly = {"text-field":name,"text-font":["Noto Sans Bold" if bold else "Noto Sans Regular"],"text-size":size,"text-max-width":8}
    if extra: ly.update(extra)
    add(id,"symbol",source,layer,labelpaint,z,filter,ly)
# Preserve the original controller's route insertion anchor and tappable POI layer IDs.
label("label-water-line","base","water",12,11,line,{"symbol-placement":"line"})
label("label-road","transportation","segment",13,12,road,{"symbol-placement":"line"})
label("label-building","buildings","building",15,11,polygon)
label("label-city","divisions","division",7,15,["all",point,["==",["get","subtype"],"locality"]],bold=True)
label("label-neighbourhood","divisions","division",12,12,["all",point,["match",["get","subtype"],["localadmin","borough","macrohood","neighborhood","microhood"],True,False]])
add("poi-dot","circle","places","place",{"circle-color":"#6C55AB","circle-radius":3,"circle-stroke-color":"#FFFFFF","circle-stroke-width":0.8},15,["has","@name"])
label("label-poi","places","place",15,11,["has","@name"],{"text-anchor":"top","text-offset":[0,0.55],"text-optional":True})
style={"version":8,"name":f"Overture {release}","sources":sources,
       "glyphs":"https://tiles.openfreemap.org/fonts/{fontstack}/{range}.pbf","layers":layers}
pack_dir=root/"MapPacks/overture-test"
pack_dir.mkdir(parents=True,exist_ok=True)
pack=json.loads((root/"MapPacks/neon-city/pack.json").read_text())
pack.update(id="overture-test",name="Overture Test",summary=f"Overture Maps {release}; online experimental data",inspiration="Open vector data comparison",author="MapX",styleOverride="style.json")
pack["theme"]["isDark"]=False
pack["theme"]["colors"].update(background="#EDECE6",water="#9BC8E8",park="#B5D8B0")
pack["theme"]["roads"].update(motorway="#FFD080",primary="#FFE3A6",secondary="#FFF7DC",minor="#FFFFFF",casing="#B9B4A8")
pack["theme"]["labels"].update(text="#343A40",halo="#F8F7F2",poi="#6C55AB")
pack["theme"]["buildings"].update(fill="#C9C5BD",outline="#A6A098",extrude3D=False)
pack["theme"]["route"].update(line="#246BFD",casing="#FFFFFF",width=7)
(pack_dir/"pack.json").write_text(json.dumps(pack,indent=2,ensure_ascii=False)+"\n")
(pack_dir/"style.json").write_text(json.dumps(style,indent=2,ensure_ascii=False)+"\n")
def edit(path, old, new):
    p=root/path
    s=p.read_text()
    assert s.count(old)==1, f"Unexpected upstream content: {path}: {old}"
    p.write_text(s.replace(old,new))
edit("App/Sources/Styles/MapPackStore.swift",'static let defaultPackID = "neon-city"','static let defaultPackID = "overture-test"')
# Preserve the same app UI. Only suppress offline download for the PMTiles test pack.
edit("App/Sources/Map/MapScreen.swift",
    '                MapControlButton(systemImage: "arrow.down.circle.fill", label: "Offline maps") { sheet = .offline }',
    '                if packs.selected?.id != "overture-test" {\n                    MapControlButton(systemImage: "arrow.down.circle.fill", label: "Offline maps") { sheet = .offline }\n                }')
# Overture places expose @name rather than OpenMapTiles name.
edit("App/Sources/Map/MapController.swift",
    'let name = feature.attribute(forKey: "name") as? String',
    'let name = (feature.attribute(forKey: "@name") ?? feature.attribute(forKey: "name")) as? String')
edit("App/Sources/Map/MapController.swift",
    'let id = feature.identifier.map { "osm:\($0)" } ?? "osm:\(coordinate.latitude),\(coordinate.longitude)"\n        onSelectPlace?(Place(id: id, name: name, coordinate: coordinate, category: category, source: "osm"))',
    'let provider = feature.attribute(forKey: "@name") != nil ? "overture" : "osm"\n        let id = feature.identifier.map { "\(provider):\($0)" } ?? "\(provider):\(coordinate.latitude),\(coordinate.longitude)"\n        onSelectPlace?(Place(id: id, name: name, coordinate: coordinate, category: category, source: provider))')
edit("Config/Base.xcconfig","CARMAPS_BUNDLE_ID_PREFIX = org.carmaps","CARMAPS_BUNDLE_ID_PREFIX = com.huangenxu.carmapsoverture")
edit("App/Resources/Info.plist","<string>CarMaps</string>","<string>CarMaps Overture</string>")
assert {x["source"] for x in layers if "source" in x} == set(themes)
assert len({x["id"] for x in layers})==len(layers)
assert "label-water-line" in {x["id"] for x in layers}
print(f"Overture style: {release}, {len(sources)} sources, {len(layers)} layers; original routing and navigation unchanged")


# Make the experiment unmistakable, including after re-signing with a reused app ID.
edit("Config/Base.xcconfig", "CURRENT_PROJECT_VERSION = 1", "CURRENT_PROJECT_VERSION = 2")
edit("App/Resources/Info.plist", "<string>CarMaps Overture</string>", "<string>Overture MapX</string>")
edit("App/Sources/Styles/MapPackStore.swift", 'private static let selectedKey = "selectedMapPack"', 'private static let selectedKey = "overtureExperimentV2SelectedPack"')
edit("App/Sources/Styles/MapPackStore.swift", "        let user = MapPackLoader.loadAll(in: Self.userPacksDirectory, origin: .user)", """        // The experiment must expose its real data pack, even if directory enumeration misses it.
        if !all.contains(where: { $0.id == Self.defaultPackID }),
           let root = Bundle.main.resourceURL {
            let directory = root.appendingPathComponent("MapPacks/overture-test", isDirectory: true)
            do {
                all.insert(try MapPackLoader.load(packDirectory: directory, origin: .bundled), at: 0)
            } catch {
                errors.append(error)
            }
        }
        if let index = all.firstIndex(where: { $0.id == Self.defaultPackID }) {
            all.insert(all.remove(at: index), at: 0)
        }
        let user = MapPackLoader.loadAll(in: Self.userPacksDirectory, origin: .user)""")
edit("App/Sources/Styles/MapPackStore.swift", "        packs.first { $0.id == selectedID } ?? packs.first", "        packs.first { $0.id == selectedID } ?? packs.first { $0.id == Self.defaultPackID }")
edit("App/Sources/Styles/StylePickerView.swift", '                    section("Included maps", packs.bundled)', """                    Text("Overture MapX · Build 2")
                        .font(.caption.bold())
                        .accessibilityIdentifier("overtureBuildMarker")
                    if !packs.bundled.contains(where: { $0.id == "overture-test" }) {
                        Text("Overture map pack failed to load")
                            .foregroundStyle(.red)
                        ForEach(Array(packs.loadErrors.enumerated()), id: \\.offset) { entry in
                            Text(entry.element).font(.caption)
                        }
                    }
                    section("Included maps", packs.bundled)""")
# Show actual selection, not a hardcoded source badge claiming successful tile rendering.
edit("App/Sources/Map/MapScreen.swift", "            .overlay(alignment: .bottom) { bottomPanel }", """            .overlay(alignment: .bottom) { bottomPanel }
            .overlay(alignment: .bottomLeading) {
                if !navigation.isNavigating {
                    Text(packs.selected.map { "Selected: " + $0.pack.name } ?? "Map pack unavailable")
                        .font(.caption2)
                        .padding(5)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.leading, 8)
                        .padding(.bottom, 24)
                        .accessibilityIdentifier("activeMapPack")
                }
            }""")
edit("AppUITests/CarMapsUITests.swift", '        XCTAssertTrue(app.staticTexts["Neon City"].waitForExistence(timeout: 5))\n        XCTAssertTrue(app.staticTexts["Blocky"].exists)', '''        XCTAssertTrue(app.staticTexts["overtureBuildMarker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Overture Test"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Blocky"].exists)
        app.buttons["Done"].tap()
        XCTAssertEqual(app.staticTexts["activeMapPack"].label, "Selected: Overture Test")''')
print("Build 2: explicit experiment identity, independent selection preference, load diagnostics, launch smoke test")
