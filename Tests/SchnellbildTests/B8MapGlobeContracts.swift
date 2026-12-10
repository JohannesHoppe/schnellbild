import CoreGraphics
import Foundation
import Metal
import simd
import XCTest
@testable import OfflineMap

/// The rows of docs/mapping/B8-map-globe.md, each checked through the app's own
/// code for every variant it names (see Contract). `reader` is the app's
/// PMTiles and vector tile reader and its renderer, `writer` the map builder
/// (Scripts/build_map_data.py, run with `python3 -I` on input made here),
/// `decompress` / `unpack` gzip's two readers (map tiles / SVGZ), `flat` /
/// `globe` the flat map and the globe. The rows only about the builder are in
/// Scripts/tests/test_contracts_map_globe.py.
enum B8Contracts {
    static let rows: [Contract] = pmtiles + gzip + vectorTiles + basemap + mercator + astronomy + attribution

    // MARK: PMTiles v3

    static let pmtiles: [Contract] = makePmtiles()

    private static func makePmtiles() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-01", variants: ["reader", "writer"]) { variant in
            // 127 bytes of header, the magic "PMTiles", version 3
            if variant == "reader" {
                let good = B8.archive([(0, 1, B8.landTile())])
                try expect((try? PMTilesArchive(data: good)) != nil, "a v3 archive opens")
                var v2 = good
                v2[7] = 2
                try expect(B8.error { try PMTilesArchive(data: v2) }, .unsupportedVersion(2), "version 2")
                var magic = good
                magic[0] = UInt8(ascii: "Q")
                try expect(B8.error { try PMTilesArchive(data: magic) }, .notPMTiles, "another magic")
                try expect(B8.error { try PMTilesArchive(data: good.prefix(126)) }, .notPMTiles, "126 bytes")
            } else {
                let out = try B8.python("""
                p = written([(0, b"x")])
                h = open(p, "rb").read()
                try:
                    b.parse_header(h[:7] + b"\\x02" + h[8:]); v2 = "read"
                except ValueError:
                    v2 = "refused"
                print(json.dumps([h[:8].decode("latin-1"), struct.unpack("<Q", h[8:16])[0], v2]))
                """)
                try expect(out, #"["PMTiles\u0003", 127, "refused"]"#, "magic and version, the root right after 127 bytes, version 2 refused")
            }
        })
        rows.append(Contract("B8-02", variants: ["reader", "writer"]) { variant in
            // Little-endian u64 offsets and counts at 0x08 … 0x58
            if variant == "reader" {
                var data = B8.archive([(0, 1, B8.landTile())])
                for (offset, value) in [(72, UInt64(11)), (80, 22), (88, 0x0102_0304_0506_0708)] {
                    withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<offset + 8, with: $0) }
                }
                let h = try PMTilesArchive(data: data).header
                try expect(h.rootOffset, 127, "root offset (0x08)")
                try expect([h.addressedTiles, h.tileEntries, h.tileContents], [11, 22, 0x0102_0304_0506_0708], "0x48, 0x50, 0x58")
                try expect(h.dataOffset + h.dataLength, UInt64(data.count), "the data section ends the file (0x38 + 0x40)")
                try expect(h.rootOffset + h.rootLength, h.metadataOffset, "metadata after the root (0x10, 0x18)")
            } else {
                let out = try B8.python("""
                p = written([(0, b"x"), (1, b"y"), (2, b"x")])
                h = open(p, "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                print(json.dumps([f[0], f[0] + f[1] == f[2], f[2] + f[3] == f[4], f[4] + f[5] == f[6], f[6] + f[7] == len(h), f[8], f[9], f[10]]))
                """)
                try expect(out, "[127, true, true, true, true, 3, 3, 2]", "offsets in order, addressed 3, entries 3, contents 2")
            }
        })
        rows.append(Contract("B8-03", variants: ["reader", "writer"]) { variant in
            // 0x60 clustered, 0x61 IC, 0x62 TC, 0x63 TT, 0x64 MinZ, 0x65 MaxZ
            if variant == "reader" {
                let h = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], minZoom: 3, maxZoom: 9)).header
                try expect(h.clustered, true, "0x60")
                try expect(h.internalCompression, .gzip, "0x61")
                try expect(h.tileCompression, .gzip, "0x62")
                try expect(h.tileType, 1, "0x63")
                try expect([h.minZoom, h.maxZoom], [3, 9], "0x64, 0x65")
            } else {
                let out = try B8.python("""
                h = open(written([(0, b"x")], 2, 6), "rb").read()
                print(json.dumps([list(h[96:102]), b.parse_header(h)["max_zoom"]]))
                """)
                try expect(out, "[[1, 2, 2, 1, 2, 6], 6]", "clustered, gzip, gzip, MVT, zoom 2 to 6")
            }
        })
        rows.append(Contract("B8-05", variants: ["reader", "writer"]) { variant in
            // Clustered: 0x01; the first tile entry at offset 0, the others at the same or a lower offset (a repeat)
            if variant == "reader" {
                var data = B8.archive([(0, 1, B8.landTile()), (1, 1, B8.landTile(kind: "x"))])
                try expect(try PMTilesArchive(data: data).header.clustered, true, "0x01")
                data[96] = 0
                let unclustered = try PMTilesArchive(data: data)
                try expect(unclustered.header.clustered, false, "0x00")
                try expect(unclustered.tile(z: 1, x: 0, y: 0) != nil, "an archive not clustered reads alike")
            } else {
                let out = try B8.python("""
                h = open(written([(0, b"aa"), (1, b"bbb"), (2, b"aa")]), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                entries = b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], 2))
                print(json.dumps([h[96], [e[3] for e in entries]]))
                """)
                let parsed = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [Any]
                try expect(parsed?[0] as? Int, 1, "clustered")
                let offsets = (parsed?[1] as? [Int]) ?? []
                try expect(offsets.first, 0, "the first entry at offset 0")
                try expect(offsets.count == 3 && offsets[2] == 0 && offsets[1] > 0, "the repeat points back to the first tile's bytes: \(offsets)")
            }
        })
        rows.append(Contract("B8-06", variants: ["reader", "writer"]) { variant in
            // 0x00 Unknown, 0x01 None, 0x02 gzip, 0x03 brotli, 0x04 zstd
            if variant == "reader" {
                try expect((0...4).map { PMTilesArchive.Compression(rawValue: $0) },
                           [.unknown, PMTilesArchive.Compression.none, .gzip, .brotli, .zstd], "the values")
            } else {
                let out = try B8.python("""
                r = [b.decompress(b"ab", 1) == b"ab", b.decompress(gzip.compress(b"ab"), 2) == b"ab"]
                for c in (0, 3, 4):
                    try:
                        b.decompress(b"ab", c); r.append("read")
                    except ValueError:
                        r.append("refused")
                print(json.dumps(r))
                """)
                try expect(out, #"[true, true, "refused", "refused", "refused"]"#, "none and gzip read, unknown, brotli and zstd refused")
            }
        })
        rows.append(Contract("B8-07", variants: ["reader", "writer"]) { variant in
            // IC: the root directory, the metadata and every leaf
            if variant == "reader" {
                for ic: UInt8 in [1, 2] {
                    let archive = try PMTilesArchive(data: B8.archive([(5, 1, B8.landTile())], internal: ic, leafLevels: 1))
                    try expect(archive.tile(z: 2, x: 0, y: 0) != nil, "a tile through a leaf, IC \(ic)")
                    try expect(archive.metadata["name"] as? String, "test", "the metadata, IC \(ic)")
                }
                for ic: UInt8 in [0, 3, 4] {
                    try expect(B8.error { try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], internal: ic)) },
                               .malformed("directory compression"), "IC \(ic) refused at opening")
                }
            } else {
                let out = try B8.python("""
                h = open(written([(0, b"x")]), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                meta = json.loads(b.decompress(h[f[2]:f[2] + f[3]], h[97]))
                print(json.dumps([h[97], len(b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], h[97]))), meta["name"]]))
                """)
                try expect(out, #"[2, 1, "t"]"#, "IC gzip: root and metadata in gzip")
            }
        })
        rows.append(Contract("B8-08", variants: ["reader", "writer"]) { variant in
            // TC: the compression of all tiles; one the reader can't unpack is refused at opening
            if variant == "reader" {
                for tc: UInt8 in [1, 2] {
                    let archive = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], tiles: tc))
                    try expect(archive.tile(z: 0, x: 0, y: 0).flatMap { try? VectorTile(data: $0) }?.layers["earth"] != nil,
                               "TC \(tc): the tile reads")
                }
                for tc: UInt8 in [0, 3, 4] {
                    try expect(B8.error { try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], tiles: tc)) },
                               .unsupportedTiles(compression: tc, type: 1), "TC \(tc) refused at opening")
                }
            } else {
                let out = try B8.python("""
                r = [open(written([(0, b"x")]), "rb").read()[98]]
                for c in (2, 1, 3, 4):
                    try:
                        b.check_source_tiles({"tile_compression": c, "tile_type": 1}); r.append("read")
                    except ValueError:
                        r.append("refused")
                print(json.dumps(r))
                """)
                try expect(out, #"[2, "read", "refused", "refused", "refused"]"#, "writes gzip tiles; reads a source of gzip tiles only")
            }
        })
        rows.append(Contract("B8-09", variants: ["reader", "writer"]) { variant in
            // TT: 0x01 MVT; the map draws MVT only, another type is refused at opening
            if variant == "reader" {
                try expect((try? PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], type: 1))) != nil, "MVT opens")
                for tt: UInt8 in [0, 2, 3, 4, 5, 6] {
                    try expect(B8.error { try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], type: tt)) },
                               .unsupportedTiles(compression: 2, type: tt), "TT \(tt) refused at opening")
                }
            } else {
                let out = try B8.python("""
                r = [open(written([(0, b"x")]), "rb").read()[99]]
                for t in (1, 0, 2, 6):
                    try:
                        b.check_source_tiles({"tile_compression": 2, "tile_type": t}); r.append("read")
                    except ValueError:
                        r.append("refused")
                print(json.dumps(r))
                """)
                try expect(out, #"[1, "read", "refused", "refused", "refused"]"#, "writes MVT; reads a source of MVT only")
            }
        })
        rows.append(Contract("B8-10", variants: ["reader", "writer"]) { variant in
            // MinZ / MaxZ, MaxZ ≥ MinZ; beyond MaxZ the renderer draws from the MaxZ tile
            if variant == "reader" {
                let renderer = MapRenderer(archive: try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], minZoom: 0, maxZoom: 7)), places: nil)
                try expect([renderer.archive.header.minZoom, renderer.sourceMaxZoom], [0, 7], "MinZ, MaxZ")
                let s = renderer.source(for: TileKey(z: 9, x: 5, y: 6))
                try expect([s.key.z, s.key.x, s.key.y, s.sub, s.ox, s.oy], [7, 1, 1, 4, 1, 2], "zoom 9 drawn from its zoom 7 tile")
            } else {
                let out = try B8.python("""
                h = open(written([(0, b"x")], 0, 7), "rb").read()
                print(json.dumps(list(h[100:102])))
                """)
                try expect(out, "[0, 7]", "MinZ 0, MaxZ 7")
            }
        })
        rows.append(Contract("B8-12", variants: ["reader", "writer"]) { variant in
            // The entry count, ids, runs, lengths and offsets as protobuf varints (300 = AC 02)
            if variant == "reader" {
                let value = try Data([0xAC, 0x02]).withUnsafeBytes { raw -> UInt64 in
                    var reader = ProtoReader(raw)
                    return try reader.varint()
                }
                try expect(value, 300, "AC 02")
                let entries = PMTilesArchive.parseDirectory(Data([1, 0xAC, 0x02, 1, 10, 1]))
                try expect(entries?.first?.tileID, 300, "a tile id of two bytes")
            } else {
                let out = try B8.python("""
                o = bytearray(); b.write_varint(300, o)
                print(json.dumps([o.hex(), b.read_varint(bytes(o), 0)[0]]))
                """)
                try expect(out, #"["ac02", 300]"#, "300 written and read")
            }
        })
        rows.append(Contract("B8-13", variants: ["reader", "writer"]) { variant in
            // Tile ids delta-encoded
            if variant == "reader" {
                let entries = PMTilesArchive.parseDirectory(Data([2, 5, 4, 1, 1, 10, 20, 1, 0]))
                try expect(entries?.map(\.tileID), [5, 9], "ids 5, 5 + 4")
            } else {
                let out = try B8.python("""
                print(gzip.decompress(b.serialize_directory([(5, 1, 10, 0), (9, 1, 20, 10)])).hex())
                """)
                try expect(out, "0205040101" + "0a14" + "0100", "count 2, ids as 5 and 4")
            }
        })
        rows.append(Contract("B8-14", variants: ["reader", "writer"]) { variant in
            // In the order count, TileIDs, RunLengths, Lengths, Offsets
            if variant == "reader" {
                let entries = PMTilesArchive.parseDirectory(Data([2, 1, 2, 3, 1, 10, 20, 1, 0]))
                try expect(entries?.map(\.tileID), [1, 3], "ids")
                try expect(entries?.map(\.runLength), [3, 1], "runs")
                try expect(entries?.map(\.length), [10, 20], "lengths")
                try expect(entries?.map(\.offset), [0, 10], "offsets")
            } else {
                let out = try B8.python("""
                print(gzip.decompress(b.serialize_directory([(1, 3, 10, 0), (3, 1, 20, 10)])).hex())
                """)
                try expect(out, "0201020301" + "0a14" + "0100", "count, ids, runs, lengths, offsets")
            }
        })
        rows.append(Contract("B8-15", variants: ["reader", "writer"]) { variant in
            // Offset 0 after the first entry: the previous entry's offset + length; else value − 1
            if variant == "reader" {
                try expect(PMTilesArchive.parseDirectory(Data([2, 1, 1, 1, 1, 10, 20, 1, 0]))?.map(\.offset), [0, 10], "0: right after")
                try expect(PMTilesArchive.parseDirectory(Data([2, 1, 1, 1, 1, 10, 20, 1, 51]))?.map(\.offset), [0, 50], "51: at 50")
                try expect(PMTilesArchive.parseDirectory(Data([1, 1, 1, 10, 0])) == nil, "0 for the first entry is malformed")
            } else {
                let out = try B8.python("""
                d = gzip.decompress(b.serialize_directory([(1, 1, 10, 0), (2, 1, 20, 10), (3, 1, 5, 50)]))
                print(json.dumps([list(d[-3:]), [e[3] for e in b.parse_directory(d)]]))
                """)
                try expect(out, "[[1, 0, 51], [0, 10, 50]]", "written 1, 0, 51; read back 0, 10, 50")
            }
        })
        rows.append(Contract("B8-16", variants: ["reader", "writer"]) { variant in
            // Run length 0: a leaf directory, its offset in the leaf section; a tile's in the data section
            if variant == "reader" {
                let archive = try PMTilesArchive(data: B8.archive([(1, 1, B8.landTile(kind: "a")), (2, 1, B8.landTile(kind: "b"))], leafLevels: 1))
                try expect(B8.kind(archive.tile(z: 1, x: 0, y: 1)), "b", "the tile found through the leaf")
            } else {
                let written = try B8.largeWritten()
                let archive = try PMTilesArchive(data: written.data)
                try expect(archive.header.leafLength > 0, "the builder wrote leaf directories")
                for sample in written.samples {
                    try expect(archive.tile(z: sample.z, x: sample.x, y: sample.y), sample.data,
                               "the builder's tile \(sample.z)/\(sample.x)/\(sample.y), read by the app through its leaf")
                }
            }
        })
        rows.append(Contract("B8-17", variants: ["reader", "writer"]) { variant in
            // A length MUST be greater than 0
            if variant == "reader" {
                try expect(PMTilesArchive.slice(Data(count: 100), 10, 0) == nil, "a length of 0 is missing")
                let archive = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], zeroLength: true))
                try expect(archive.tile(z: 0, x: 0, y: 0) == nil, "a tile of length 0 reads as missing")
            } else {
                let out = try B8.python("""
                h = open(written([(0, b""), (1, b"x")]), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                print(json.dumps([[e[2] > 0 for e in b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], 2))], f[8]]))
                """)
                try expect(out, "[[true], 1]", "the empty tile left out")
            }
        })
        rows.append(Contract("B8-18", variants: ["reader", "writer"]) { variant in
            // A run of 3 from tile 5: tiles 5, 6 and 7
            if variant == "reader" {
                let archive = try PMTilesArchive(data: B8.archive([(5, 3, B8.landTile())]))
                let ids: [UInt64] = (4...8).map { $0 }
                let found = ids.map { id -> Bool in let (z, x, y) = B8.zxy(id); return archive.tile(z: z, x: x, y: y) != nil }
                try expect(found, [false, true, true, true, false], "tiles 4 … 8")
            } else {
                let out = try B8.python("""
                h = open(written([(5, b"x"), (6, b"x"), (7, b"x"), (8, b"y")]), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                print(json.dumps([[e[0], e[1]] for e in b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], 2))]))
                """)
                try expect(out, "[[5, 3], [8, 1]]", "one entry of run 3")
            }
        })
        rows.append(Contract("B8-19", variants: ["reader", "writer"]) { variant in
            // More than one level of leaves is discouraged; the spec sets no maximum
            if variant == "reader" {
                let three = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], leafLevels: 3))
                try expect(three.tile(z: 0, x: 0, y: 0) != nil, "three levels of leaves read")
                let four = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], leafLevels: 4))
                try expect(four.tile(z: 0, x: 0, y: 0) == nil, "a fourth level reads as missing (the reference reader's limit)")
                let source = try B8.text("OfflineMap/PMTiles.swift")
                try expect(!source.contains("the spec allows at most three levels"), "the comment names where the limit comes from")
                try expect(source.contains("the spec sets none"), "the comment says the spec sets no maximum")
            } else {
                let out = try B8.python(B8.randomTiles(seed: 1) + """

                h = open(written(tiles, 0, 10), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                root = b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], 2))
                leaves = [b.parse_directory(b.decompress(h[f[4] + e[3]:f[4] + e[3] + e[2]], 2)) for e in root]
                print(json.dumps([all(e[1] == 0 for e in root), all(e[1] > 0 for leaf in leaves for e in leaf)]))
                """)
                try expect(out, "[true, true]", "the root points at leaves, the leaves at tiles: one level")
            }
        })
        rows.append(Contract("B8-20", variants: ["reader", "writer"]) { variant in
            // TileID along the Hilbert curves, the spec's table
            let table: [(z: Int, x: Int, y: Int, id: UInt64)] = [(0, 0, 0, 0), (1, 0, 0, 1), (1, 0, 1, 2), (1, 1, 1, 3), (1, 1, 0, 4), (2, 0, 0, 5), (12, 3423, 1763, 19_078_479)]
            if variant == "reader" {
                try expect(table.map { PMTilesArchive.tileID(z: $0.z, x: $0.x, y: $0.y) }, table.map(\.id), "the spec's ids")
                try expect((try? PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())])))?.storedTile(z: 27, x: 0, y: 0) == nil,
                           "zoom 27 beyond the safe limit of 26")
            } else {
                let out = try B8.python("""
                print(json.dumps([list(b.id_to_zxy(i)) for i in (0, 1, 2, 3, 4, 5, 19078479)]))
                """)
                try expect(out, "[" + table.map { "[\($0.z), \($0.x), \($0.y)]" }.joined(separator: ", ") + "]", "the spec's tiles")
            }
        })
        rows.append(Contract("B8-21", variants: ["reader", "writer"]) { variant in
            // Leaf directories compressed one by one
            if variant == "reader" {
                let archive = try PMTilesArchive(data: B8.archive([(1, 1, B8.landTile(kind: "a")), (4, 1, B8.landTile(kind: "b"))], twoLeaves: true))
                try expect([B8.kind(archive.tile(z: 1, x: 0, y: 0)), B8.kind(archive.tile(z: 1, x: 1, y: 0))], ["a", "b"], "a tile in each leaf")
            } else {
                let out = try B8.python(B8.randomTiles(seed: 2) + """

                h = open(written(tiles, 0, 10), "rb").read()
                f = struct.unpack("<11Q", h[8:96])
                root = b.parse_directory(b.decompress(h[f[0]:f[0] + f[1]], 2))
                print(json.dumps([len(root) > 1, all(h[f[4] + e[3]:f[4] + e[3] + 2] == b"\\x1f\\x8b" for e in root)]))
                """)
                try expect(out, "[true, true]", "each leaf a gzip member of its own")
            }
        })
        rows.append(Contract("B8-22", variants: ["reader", "writer"]) { variant in
            // MVT archives' metadata has vector_layers; attribution, type baselayer
            if variant == "reader" {
                let archive = try PMTilesArchive(data: B8.archive([(0, 1, B8.landTile())], metadata: #"{"vector_layers":[{"id":"earth"}],"type":"baselayer"}"#))
                try expect((archive.metadata["vector_layers"] as? [[String: Any]])?.first?["id"] as? String, "earth", "vector_layers")
                try expect(archive.metadata["type"] as? String, "baselayer", "type")
            } else {
                // The builder's output: the pinned map
                let metadata = try B8.bundled().archive.metadata
                let layers = (metadata["vector_layers"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
                try expect(Set(layers), ["earth", "water", "landcover", "landuse", "boundaries", "roads"], "vector_layers")
                try expect(metadata["attribution"] as? String, "© OpenStreetMap contributors", "attribution")
                try expect(metadata["type"] as? String, "baselayer", "type")
            }
        })
        return rows
    }

    // MARK: gzip and deflate

    static let gzip: [Contract] = makeGzip()

    private static func makeGzip() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-23", variants: ["decompress", "unpack", "writer"]) { variant in
            // ID1 31, ID2 139, CM 8; a decompressor must check them
            if variant == "writer" {
                try expect(try B8.python(#"print(b.gzip_bytes(b"tile")[:3].hex())"#), "1f8b08", "ID1, ID2, CM")
                return
            }
            let good = B8.member(B8.storedHello)
            try expect(B8.read(good, variant), "hello", "a gzip member")
            for (at, value) in [(0, UInt8(0x1E)), (1, 0x8C), (2, 7)] {
                var bad = good
                bad[at] = value
                try expect(B8.read(bad, variant), nil, "byte \(at) = \(value) refused")
            }
        })
        rows.append(Contract("B8-24", variants: ["decompress", "unpack"]) { variant in
            // FLG: FEXTRA (XLEN), FNAME, FCOMMENT (zero-terminated), FHCRC, in that order before the data
            var fields: [UInt8] = [0x03, 0x00, 0x41, 0x42, 0x43]
            fields += Array("a.svg".utf8)
            fields += [0]
            fields += Array("note".utf8)
            fields += [0, 0x12, 0x34]
            let member = B8.member(B8.storedHello, flags: 4 | 8 | 16 | 2, fields: fields)
            try expect(B8.read(member, variant), "hello", "past FEXTRA, FNAME, FCOMMENT and FHCRC")
            if variant == "unpack" { try expect(Gzip.unpack(member)?.integrity, .intact, "intact") }
        })
        rows.append(Contract("B8-25", variants: ["decompress", "unpack"]) { variant in
            // A reserved FLG bit (5 to 7) set: an error indication
            for bit: UInt8 in [0x20, 0x40, 0x80] {
                let member = B8.member(B8.storedHello, flags: bit)
                if variant == "decompress" {
                    try expect(Gzip.decompress(member), nil, "FLG \(bit) refused")
                } else {
                    let unpacked = Gzip.unpack(member)
                    try expect(unpacked?.integrity, .damaged, "FLG \(bit) flagged")
                    try expect(unpacked.map { String(decoding: $0.data, as: UTF8.self) }, "hello", "what decodes still shows")
                }
            }
        })
        rows.append(Contract("B8-26", variants: ["decompress", "unpack"]) { variant in
            // CRC32 (ISO 3309) and ISIZE (size mod 2^32); the decompressor need not check them
            let wrongCRC = B8.member(B8.storedHello, crc: 0xDEAD_BEEF), wrongSize = B8.member(B8.storedHello, size: 6)
            if variant == "decompress" {
                try expect(B8.read(wrongCRC, variant), "hello", "CRC32 not checked")
                try expect(B8.read(wrongSize, variant), nil, "ISIZE checked")
            } else {
                try expect(Gzip.unpack(B8.member(B8.storedHello))?.integrity, .intact, "both match")
                try expect(Gzip.unpack(wrongCRC)?.integrity, .damaged, "a CRC32 that doesn't match")
                try expect(Gzip.unpack(wrongSize)?.integrity, .damaged, "an ISIZE that doesn't match")
                try expect(CRC32.of(Data("hello".utf8)), B8.rfcCRC(Array("hello".utf8)), "the CRC32 as RFC 1952 §8 computes it")
            }
        })
        rows.append(Contract("B8-27", variants: ["decompress", "unpack"]) { variant in
            // A series of members
            let two = B8.member(B8.storedHello) + B8.member(B8.stored(Array("world!".utf8)))
            if variant == "decompress" {
                try expect(B8.read(two, variant), nil, "all or nothing: one member")
            } else {
                try expect(B8.read(two, variant), "helloworld!", "both members")
                try expect(Gzip.unpack(two)?.integrity, .intact, "intact")
            }
        })
        rows.append(Contract("B8-28", variants: ["writer"]) { _ in
            // OS 0 to 13 and 255 (unknown): the builder writes 255 on every Python and platform
            let out = try B8.python(#"print(b.gzip_bytes(b"tile")[9], b.gzip_bytes(b"")[9])"#)
            try expect(out, "255 255", "the builder's OS byte")
            // The pinned map: its root directory and its first tile (at the start of the tile data)
            let files = try FileManager.default.contentsOfDirectory(at: OfflineMapTests.mapFolder, includingPropertiesForKeys: nil)
            let url = try XCTUnwrap(files.first { $0.pathExtension == "pmtiles" }, "Scripts/fetch_map.sh puts the map into Vendor/Map")
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let header = [UInt8](try handle.read(upToCount: 127) ?? Data())
            try expect(header.count, 127, "the header")
            for (name, at) in [("root directory", 8), ("tile data", 56)] {
                var offset: UInt64 = 0
                for i in 0..<8 { offset |= UInt64(header[at + i]) << UInt64(8 * i) }
                try handle.seek(toOffset: offset)
                let member = [UInt8](try handle.read(upToCount: 10) ?? Data())
                try expect(Array(member.prefix(3)), [0x1F, 0x8B, 8], "\(name): a gzip member")
                try expect(member.count == 10 ? member[9] : 0, 255, "\(name): OS byte")
            }
        })
        rows.append(Contract("B8-29", variants: ["decompress", "unpack"]) { variant in
            // Compression's COMPRESSION_ZLIB is raw deflate (RFC 1951): a stored block
            try expect(String(decoding: RawDeflate.decode(Data(B8.storedHello), capacity: 100), as: UTF8.self), "hello", "RawDeflate")
            try expect(B8.read(B8.member(B8.storedHello), variant), "hello", "inside gzip's frame")
        })
        return rows
    }

    // MARK: Mapbox Vector Tile 2.1

    static let vectorTiles: [Contract] = makeVectorTiles()

    private static func makeVectorTiles() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-30", variants: ["reader", "writer"]) { variant in
            // Tile: repeated Layer layers = 3
            if variant == "reader" {
                var tile = OfflineMapTests.Proto()
                tile.uint(1, 7)   // another field, skipped
                tile.bytesField(3, B8.layer("earth", [B8.feature(3, B8.square)]))
                try expect(try VectorTile(data: Data(tile.bytes)).layers.keys.sorted(), ["earth"], "the layer of field 3")
            } else {
                let out = try B8.python("""
                t = b.field_bytes(3, layer("earth", [feature(3, SQUARE)])) + b.field_bytes(3, layer("roads", [feature(2, LINE)]))
                print(json.dumps([f for f, _, _, _ in b.fields(b.thin_tile(t))]))
                """)
                try expect(out, "[3, 3]", "layers as field 3")
            }
        })
        rows.append(Contract("B8-31", variants: ["reader", "writer"]) { variant in
            // Layer: version 15, name 1, features 2, keys 3, values 4, extent 5 (default 4096)
            if variant == "reader" {
                var layer = OfflineMapTests.Proto()
                layer.uint(15, 2)
                layer.string(1, "water")
                layer.bytesField(2, B8.feature(3, B8.square, tags: [0, 0]))
                layer.string(3, "kind")
                var value = OfflineMapTests.Proto()
                value.string(1, "lake")
                layer.bytesField(4, value.bytes)
                var withExtent = layer
                withExtent.uint(5, 8192)
                var tile = OfflineMapTests.Proto(), tile2 = OfflineMapTests.Proto()
                tile.bytesField(3, layer.bytes)
                tile2.bytesField(3, withExtent.bytes)
                let read = try VectorTile(data: Data(tile.bytes)).layers["water"]
                try expect(read?.extent, 4096, "default extent")
                try expect(read?.features.first?["kind"], .string("lake"), "keys and values")
                try expect(try VectorTile(data: Data(tile2.bytes)).layers["water"]?.extent, 8192, "extent 5")
            } else {
                let out = try B8.python("""
                o = b.thin_layer("roads", layer("roads", [feature(2, LINE, [0, 0])], ["kind"], [b.string_value("highway")], 8192))
                print(json.dumps([[f, t] for f, t, _, _ in b.fields(o)]))
                """)
                try expect(out, "[[15, 0], [1, 2], [2, 2], [3, 2], [4, 2], [5, 0]]", "version first, then name, features, keys, values, extent")
            }
        })
        rows.append(Contract("B8-32", variants: ["reader", "writer"]) { variant in
            // Value: string 1, float 2, double 3, int 4, uint 5, sint 6, bool 7
            if variant == "reader" {
                func value(_ build: (inout OfflineMapTests.Proto) -> Void) throws -> VectorTile.Value? {
                    var v = OfflineMapTests.Proto()
                    build(&v)
                    var layer = OfflineMapTests.Proto()
                    layer.string(1, "l")
                    layer.bytesField(2, B8.feature(1, [9, 0, 0], tags: [0, 0]))
                    layer.string(3, "k")
                    layer.bytesField(4, v.bytes)
                    var tile = OfflineMapTests.Proto()
                    tile.bytesField(3, layer.bytes)
                    return try VectorTile(data: Data(tile.bytes)).layers["l"]?.features.first?["k"]
                }
                try expect(try value { $0.string(1, "x") }, .string("x"), "string")
                try expect(try value { $0.key(2, 5); $0.bytes += withUnsafeBytes(of: Float(1.5).bitPattern.littleEndian, Array.init) }, .double(1.5), "float")
                try expect(try value { $0.key(3, 1); $0.bytes += withUnsafeBytes(of: Double(2.25).bitPattern.littleEndian, Array.init) }, .double(2.25), "double")
                try expect(try value { $0.uint(4, 7) }, .int(7), "int")
                try expect(try value { $0.uint(5, 8) }, .int(8), "uint")
                try expect(try value { $0.uint(6, 3) }, .int(-2), "sint (zigzag 3 = −2)")
                try expect(try value { $0.uint(7, 1) }, .bool(true), "bool")
            } else {
                let out = try B8.python("""
                print(json.dumps([b.value_of(b.string_value("x")), b.value_of(b.varint_bytes(4 << 3) + b.varint_bytes(2)),
                                  b.value_of(b.varint_bytes(6 << 3) + b.varint_bytes(3)), b.value_of(b.varint_bytes(7 << 3) + b.varint_bytes(1))]))
                """)
                try expect(out, #"["x", 2, -2, true]"#, "string, int, sint, bool")
            }
        })
        rows.append(Contract("B8-33", variants: ["reader", "writer"]) { variant in
            // Feature: tags 2 (packed), type 3, geometry 4 (packed); UNKNOWN 0, POINT 1, LINESTRING 2, POLYGON 3
            if variant == "reader" {
                try expect((0...3).map { VectorTile.GeometryType(rawValue: $0) }, [.unknown, .point, .line, .polygon], "the types")
                let layer = B8.layer("l", [B8.feature(2, [9, 0, 0, 10, 2, 2])])
                var tile = OfflineMapTests.Proto()
                tile.bytesField(3, layer)
                try expect(try VectorTile(data: Data(tile.bytes)).layers["l"]?.features.first?.type, .line, "type 3 = 2")
            } else {
                let out = try B8.python("""
                o = b.thin_layer("roads", layer("roads", [feature(2, LINE, [0, 0])], ["kind"], [b.string_value("highway")]))
                f = next(v for n, _, v, _ in b.fields(o) if n == 2)
                print(json.dumps([[n, t] for n, t, _, _ in b.fields(f)]))
                """)
                try expect(out, "[[2, 2], [3, 0], [4, 2]]", "tags packed, type, geometry packed")
            }
        })
        rows.append(Contract("B8-34", variants: ["reader"]) { _ in
            // Tags in pairs, indices within the keys and values
            func read(_ tags: [UInt64]) -> Bool {
                var layer = OfflineMapTests.Proto()
                layer.string(1, "l")
                layer.bytesField(2, B8.feature(1, [9, 0, 0], tags: tags))
                layer.string(3, "k")
                var value = OfflineMapTests.Proto()
                value.string(1, "v")
                layer.bytesField(4, value.bytes)
                var tile = OfflineMapTests.Proto()
                tile.bytesField(3, layer.bytes)
                return (try? VectorTile(data: Data(tile.bytes))) != nil
            }
            try expect([read([0, 0]), read([0]), read([1, 0]), read([0, 1])], [true, false, false, false], "a pair, an odd count, a key index 1, a value index 1")
        })
        rows.append(Contract("B8-35", variants: ["reader", "writer"]) { variant in
            // CommandInteger: id & 7, count >> 3; MoveTo 1, LineTo 2, ClosePath 7: MoveTo(1) 9, LineTo(1) 10, ClosePath(1) 15
            if variant == "reader" {
                let f = try B8.decode([9, 4, 4, 18, 2, 0, 0, 2, 15], type: 3)
                try expect(f.points, [CGPoint(x: 2, y: 2), CGPoint(x: 3, y: 2), CGPoint(x: 3, y: 3), CGPoint(x: 2, y: 2)], "MoveTo, LineTo(2), ClosePath")
                try expect((try? B8.decode([11, 0, 0], type: 1)) == nil, "command id 3 is malformed")
            } else {
                let out = try B8.python(#"print(json.dumps(b.packed(b.encode_lines([[(1, 1), (2, 2), (3, 3)]]))))"#)
                try expect(out, "[9, 2, 2, 18, 2, 2, 2, 2]", "MoveTo(1) 9, LineTo(2) 18")
            }
        })
        rows.append(Contract("B8-36", variants: ["reader", "writer"]) { variant in
            // ParameterInteger zigzag: (n >> 1) ^ -(n & 1); encoded (v << 1) ^ (v >> 31)
            let pairs: [(UInt64, Int)] = [(0, 0), (1, -1), (2, 1), (3, -2), (4_294_967_294, 2_147_483_647), (4_294_967_295, -2_147_483_648)]
            if variant == "reader" {
                try expect(pairs.map { zigzag($0.0) }, pairs.map(\.1), "the spec's pairs")
            } else {
                let out = try B8.python("""
                print(json.dumps([b.packed(b.encode_lines([[(0, 0), (v, 0)]]))[4] for v in (0, -1, 1, -2, 2147483647, -2147483648)]))
                """)
                try expect(out, "[" + pairs.map { String($0.0) }.joined(separator: ", ") + "]", "encoded as the spec's pairs")
            }
        })
        rows.append(Contract("B8-37", variants: ["reader", "writer"]) { variant in
            // Coordinates relative to the cursor; MoveTo starts a new line / ring / point
            if variant == "reader" {
                let f = try B8.decode([9, 2, 2, 10, 2, 2, 9, 10, 10, 10, 1, 1], type: 2)
                try expect(f.points, [CGPoint(x: 1, y: 1), CGPoint(x: 2, y: 2), CGPoint(x: 7, y: 7), CGPoint(x: 6, y: 6)], "the cursor carried across parts")
                try expect(f.partEnds, [2, 4], "two lines")
                let points = try B8.decode([17, 2, 2, 4, 4], type: 1)
                try expect(points.partEnds, [1, 2], "a multipoint: a part per point")
            } else {
                let out = try B8.python(#"print(json.dumps(b.decode_lines(b.encode_lines([[(1, 1), (2, 2)], [(7, 7), (6, 6)]]))))"#)
                try expect(out, "[[[1, 1], [2, 2]], [[7, 7], [6, 6]]]", "two lines round trip")
            }
        })
        rows.append(Contract("B8-38", variants: ["reader"]) { _ in
            // ClosePath ends at the ring's start; its count MUST be 1 (the reader is lenient)
            let f = try B8.decode([9, 0, 0, 26, 2, 0, 0, 2, 1, 0, 15], type: 3)
            try expect(f.points.last, CGPoint(x: 0, y: 0), "back to the first point")
            let counted = try B8.decode([9, 0, 0, 26, 2, 0, 0, 2, 1, 0, 23], type: 3)
            try expect(counted.points.count, 5, "a count of 2 read as one ClosePath")
        })
        rows.append(Contract("B8-39", variants: ["reader"]) { _ in
            // Exterior rings clockwise, interior counterclockwise (y down): the hole stays open under non-zero filling
            // Outer square 0…4096 clockwise, inner 1024…3072 counterclockwise
            let outer: [UInt64] = [9, 0, 0, 26, 8192, 0, 0, 8192, 8191, 0, 15]
            let inner: [UInt64] = [9, 2048, 6143, 26, 0, 4096, 4096, 0, 0, 4095, 15]   // from the cursor at (0, 4096)
            let tile = B8.tile([("earth", [B8.feature(3, outer + inner)])])
            let image = try B8.render(tile, TileKey(z: 7, x: 0, y: 0))
            try expect(B8.pixel(image, 20, 20), B8.rgb(MapPalette.light.land), "inside the outer ring: land")
            try expect(B8.pixel(image, 128, 128), B8.rgb(MapPalette.light.water), "inside the hole: the water below")
        })
        rows.append(Contract("B8-40", variants: ["reader", "writer"]) { variant in
            // 0 is the top or left edge, extent the bottom or right; y down
            if variant == "reader" {
                // A square over the tile's top-left quarter (0…2048)
                let tile = B8.tile([("earth", [B8.feature(3, [9, 0, 0, 26, 4096, 0, 0, 4096, 4095, 0, 15])])])
                let image = try B8.render(tile, TileKey(z: 7, x: 0, y: 0))
                try expect(B8.pixel(image, 30, 30), B8.rgb(MapPalette.light.land), "top left: land")
                try expect(B8.pixel(image, 220, 220), B8.rgb(MapPalette.light.water), "bottom right: water")
            } else {
                let out = try B8.python(#"print(json.dumps([[round(v, 6) for v in b.tile_to_lat_lon(0, 0, 0, 4096, g, g)] for g in (0, 4096)]))"#)
                try expect(out, "[[85.051129, -180.0], [-85.051129, 180.0]]", "0: north-west corner, 4096: south-east")
            }
        })
        return rows
    }

    // MARK: Protomaps basemap layers and kinds

    static let basemap: [Contract] = makeBasemap()

    private static func makeBasemap() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-41", variants: ["reader", "writer"]) { variant in
            // earth: polygons of kind earth
            if variant == "reader" {
                let line = B8.tile([("earth", [B8.feature(2, [9, 0, 2048, 10, 8192, 0])])])
                try expect(B8.pixel(try B8.render(line, TileKey(z: 7, x: 0, y: 0)), 128, 128), B8.rgb(MapPalette.light.water), "an earth line isn't land")
                let polygon = B8.tile([("earth", [B8.feature(3, B8.square)])])
                try expect(B8.pixel(try B8.render(polygon, TileKey(z: 7, x: 0, y: 0)), 128, 128), B8.rgb(MapPalette.light.land), "an earth polygon is")
            } else {
                let out = try B8.python("""
                o = b.thin_layer("earth", layer("earth", [feature(3, SQUARE, [0, 0]), feature(2, LINE, [0, 0])], ["kind"], [b.string_value("earth")]))
                print(json.dumps([[n, t] for n, t, _, _ in b.fields(o) if n in (2, 3)]))
                """)
                try expect(out, "[[2, 2]]", "one feature, the polygon, without attributes")
            }
        })
        rows.append(Contract("B8-42", variants: ["reader", "writer"]) { variant in
            // water: waterway lines from zoom 9 (river), 9 / 10 (canal), 13 (stream), beyond the map's zoom 7
            if variant == "reader" {
                for kind in ["river", "canal", "stream"] {
                    let tile = B8.tile([("earth", [B8.feature(3, B8.square)]), ("water", [B8.feature(2, [9, 0, 0, 10, 2048, 2048], tags: [0, 0])])],
                                       keys: ["kind"], values: [kind])
                    let image = try B8.render(tile, TileKey(z: 12, x: 0, y: 0))
                    try expect(B8.pixel(image, 128, 128), B8.rgb(MapPalette.light.land), "no \(kind) line drawn at zoom 12")
                }
                let lake = B8.tile([("water", [B8.feature(3, B8.square)])])
                try expect(B8.pixel(try B8.render(lake, TileKey(z: 7, x: 0, y: 0)), 128, 128), B8.rgb(MapPalette.light.water), "water areas drawn")
                try expect(!(try B8.text("OfflineMap/MapStyle.swift")).contains("riverWidth"), "no width for river lines")
            } else {
                // The builder's output: the pinned map's water layer has areas and label points, no lines
                let renderer = try B8.bundled()
                for (x, y) in [(42, 62), (66, 42), (100, 52), (37, 68), (110, 49)] {   // Amazon, Rhine, Ganges, Mississippi, Yangtze
                    let lines = renderer.sourceTile(TileKey(z: 7, x: x, y: y))?.layers["water"]?.features.filter { $0.type == .line } ?? []
                    try expect(lines.count, 0, "water lines in tile 7/\(x)/\(y)")
                }
            }
        })
        rows.append(Contract("B8-43", variants: ["reader", "writer"]) { variant in
            // boundaries: kind country / region, kind_detail = admin level, disputed true
            if variant == "reader" {
                func border(_ kind: String, _ detail: Int, zoom: Int = 7) throws -> Bool {
                    let tile = B8.tile([("earth", [B8.feature(3, B8.square)]), ("boundaries", [B8.feature(2, [9, 4096, 0, 10, 0, 8192], tags: [0, 0, 1, 1])])],
                                       keys: ["kind", "kind_detail"], values: [kind, detail])
                    let image = try B8.render(tile, TileKey(z: zoom, x: 0, y: 0))
                    return (0..<256).contains { B8.pixel(image, 128, $0) != B8.rgb(MapPalette.light.land) }
                }
                try expect(try border("country", 2), true, "a country border")
                try expect(try border("region", 4), true, "a region border at zoom 7")
                try expect(try border("region", 4, zoom: 3), false, "no region border below zoom 4")
                try expect(try border("unrecognized_country", 3), false, "an unrecognized country's line (Natural Earth, level 3)")
            } else {
                let out = try B8.python("""
                print(json.dumps([b.draws_as_state_border(k, d) for k, d in (("country", 2), ("region", 4), ("unrecognized_country", 3), ("macroregion", 3))]))
                """)
                try expect(out, "[true, false, false, false]", "the state borders as the renderer draws them")
            }
        })
        rows.append(Contract("B8-44", variants: ["reader", "writer"]) { variant in
            // Glaciers: landuse from zoom 2, landcover from zoom 0; both drawn as one fill
            if variant == "reader" {
                let glacier = B8.rgb(MapPalette.light.glacier)
                let landuse = B8.tile([("earth", [B8.feature(3, B8.square)]), ("landuse", [B8.feature(3, B8.square, tags: [0, 0])])], keys: ["kind"], values: ["glacier"])
                try expect(B8.pixel(try B8.render(landuse, TileKey(z: 2, x: 0, y: 0)), 128, 128), glacier, "landuse glacier drawn")
                let landcover = B8.tile([("earth", [B8.feature(3, B8.square)]), ("landcover", [B8.feature(3, B8.square, tags: [0, 0])])], keys: ["kind"], values: ["glacier"])
                try expect(B8.pixel(try B8.render(landcover, TileKey(z: 0, x: 0, y: 0)), 128, 128), glacier, "landcover glacier drawn at zoom 0")
                let forest = B8.tile([("earth", [B8.feature(3, B8.square)]), ("landcover", [B8.feature(3, B8.square, tags: [0, 0])])], keys: ["kind"], values: ["forest"])
                try expect(B8.pixel(try B8.render(forest, TileKey(z: 0, x: 0, y: 0)), 128, 128), B8.rgb(MapPalette.light.land), "other landcover not drawn")
                // Both layers overlapping (landcover's left half, landuse's whole tile) at zoom 5, where
                // the light map outlines glaciers: no edge inside the ice, the outline outside it
                let half: [UInt64] = [9, 0, 0, 26, 4096, 0, 0, 8192, 4095, 0, 15]
                let both = B8.tile([("earth", [B8.feature(3, B8.square)]),
                                    ("landcover", [B8.feature(3, half, tags: [0, 0])]),
                                    ("landuse", [B8.feature(3, half, tags: [0, 0]), B8.feature(3, B8.square, tags: [0, 0])])],
                                   keys: ["kind"], values: ["glacier"])
                let image = try B8.render(both, TileKey(z: 5, x: 0, y: 0))
                try expect((0..<256).allSatisfy { B8.pixel(image, $0, 128) == glacier }, "one fill, no edge where the layers overlap")
                let island: [UInt64] = [9, 2048, 2048, 26, 4096, 0, 0, 4096, 4095, 0, 15]
                let lone = B8.tile([("earth", [B8.feature(3, B8.square)]), ("landcover", [B8.feature(3, island, tags: [0, 0])])], keys: ["kind"], values: ["glacier"])
                let outlined = try B8.render(lone, TileKey(z: 5, x: 0, y: 0))
                try expect(B8.pixel(outlined, 128, 128), glacier, "inside the ice")
                try expect(B8.pixel(outlined, 63, 128) != B8.rgb(MapPalette.light.land), true, "the outline at the ice's edge")
                try expect(B8.pixel(outlined, 32, 128), B8.rgb(MapPalette.light.land), "land beyond it")
            } else {
                let out = try B8.python("""
                t = (b.field_bytes(3, layer("landcover", [feature(3, SQUARE, [0, 0]), feature(3, SQUARE, [0, 1])], ["kind"], [b.string_value("glacier"), b.string_value("forest")]))
                     + b.field_bytes(3, layer("landuse", [feature(3, SQUARE, [0, 0]), feature(3, SQUARE, [0, 1])], ["kind"], [b.string_value("glacier"), b.string_value("park")])))
                o = b.thin_tile(t)
                names = [next(bytes(x).decode() for n, _, x, _ in b.fields(v) if n == 1) for _, _, v, _ in b.fields(o)]
                counts = [sum(1 for n, _, _, _ in b.fields(v) if n == 2) for _, _, v, _ in b.fields(o)]
                print(json.dumps([names, counts]))
                """)
                try expect(out, #"[["landcover", "landuse"], [1, 1]]"#, "each layer's glacier kept, nothing else")
                // The pinned map: landcover glaciers at zoom 0 and 1 (Greenland, Antarctica), none of another kind
                let renderer = try B8.bundled()
                for key in [TileKey(z: 0, x: 0, y: 0), TileKey(z: 1, x: 0, y: 1), TileKey(z: 1, x: 1, y: 1), TileKey(z: 1, x: 0, y: 0)] {
                    let features = renderer.sourceTile(key)?.layers["landcover"]?.features ?? []
                    try expect(features.isEmpty, false, "landcover glaciers in tile \(key.z)/\(key.x)/\(key.y)")
                    try expect(features.allSatisfy { $0["kind"]?.string == "glacier" }, true, "only glaciers in tile \(key.z)/\(key.x)/\(key.y)")
                }
                let pixels = try B8.renderBundled(TileKey(z: 0, x: 0, y: 0))
                try expect(B8.pixel(pixels, 128, 245), B8.rgb(MapPalette.light.glacier), "Antarctica's inland ice at zoom 0")
            }
        })
        rows.append(Contract("B8-45", variants: ["reader", "writer"]) { variant in
            // roads: highway, major_road (trunk, primary; secondary and tertiary from zoom 9), minor_road …; no medium_road (Tiles v4)
            if variant == "reader" {
                try expect(MapStyle.roads.map(\.kind), ["minor_road", "major_road", "highway"], "the road kinds styled")
                try expect(MapStyle.roads.map(\.fromZoom), [11, 6, 3], "from which zoom")
                let tile = B8.tile([("earth", [B8.feature(3, B8.square)]), ("roads", [B8.feature(2, [9, 0, 128, 10, 8192, 0], tags: [0, 0])])],
                                   keys: ["kind"], values: ["medium_road"])
                let image = try B8.render(tile, TileKey(z: 12, x: 0, y: 0))
                try expect((0..<256).allSatisfy { B8.pixel(image, $0, 128) == B8.rgb(MapPalette.light.land) }, "a kind the vendor doesn't have isn't drawn")
            } else {
                // The builder's output: the pinned map's road kinds
                let renderer = try B8.bundled()
                var kinds: Set<String> = []
                for (x, y) in [(113, 50), (66, 42), (37, 48), (64, 43), (100, 56)] {   // Tokyo, the Rhine, New York, Paris, India
                    for feature in renderer.sourceTile(TileKey(z: 7, x: x, y: y))?.layers["roads"]?.features ?? [] {
                        kinds.insert(feature["kind"]?.string ?? "")
                    }
                }
                try expect(kinds.isSubset(of: ["highway", "major_road", "minor_road", "other"]), "the pinned map's road kinds: \(kinds.sorted())")
                try expect(kinds.contains("major_road") && kinds.contains("highway"), "highways and major roads drawn")
            }
        })
        rows.append(Contract("B8-47", variants: ["reader", "writer"]) { variant in
            // min_zoom = the vendor's zoom + 1: 512 px zooms to 256 px logical zooms, the app's zoom (256 points a tile)
            if variant == "reader" {
                try expect(WebMercator.worldSize(zoom: 0), 256, "the app's zoom: 256 points a tile")
                var point = OfflineMapTests.Proto()
                point.bytesField(2, OfflineMapTests.Proto.packed([0, 0, 1, 1]))
                point.uint(3, 1)
                point.bytesField(4, OfflineMapTests.Proto.packed([9, 4096, 4096]))
                var layer = OfflineMapTests.Proto()
                layer.string(1, "water")
                layer.bytesField(2, point.bytes)
                layer.string(3, "name")
                layer.string(3, "min_zoom")
                var name = OfflineMapTests.Proto(), zoom = OfflineMapTests.Proto()
                name.string(1, "Lake")
                zoom.uint(4, 6)
                layer.bytesField(4, name.bytes)
                layer.bytesField(4, zoom.bytes)
                layer.uint(5, 4096)
                var tile = OfflineMapTests.Proto()
                tile.bytesField(3, layer.bytes)
                let renderer = MapRenderer(archive: try PMTilesArchive(data: B8.archive([(PMTilesArchive.tileID(z: 5, x: 16, y: 16), 1, Data(tile.bytes))], maxZoom: 5)), places: nil)
                func labelled(_ z: Double) -> Bool {
                    let viewport = MapViewport(camera: MapCamera(center: WebMercator.coordinate(unit: CGPoint(x: 16.5 / 32, y: 16.5 / 32)), zoom: z), size: CGSize(width: 400, height: 300))
                    return renderer.labelCandidates(viewport, languages: MapLanguages(order: ["en"])).contains { $0.text == "Lake" }
                }
                try expect([labelled(5.4), labelled(5.5), labelled(6)], [false, true, true], "min_zoom 6: from zoom 5.5 on (half a zoom early)")
            } else {
                let out = try B8.python("""
                class R:
                    def read(self, offset, length): return T
                vals = [b.string_value("Bergdorf"), b.string_value("locality"), b.string_value("village"), b.varint_bytes(4 << 3) + b.varint_bytes(13)]
                T = b.field_bytes(3, layer("places", [feature(1, bytes([9, 2, 2]), [0, 0, 1, 1, 2, 2, 3, 3])], ["name", "kind", "kind_detail", "min_zoom"], vals))
                b._reader = R()
                print(json.dumps([r[4] for r in b.places_work([(0, 0, len(T))])]))
                """)
                try expect(out, "[13]", "min_zoom kept as the vendor wrote it")
            }
        })
        return rows
    }

    // MARK: Web Mercator, flat map and globe

    static let mercator: [Contract] = makeMercator()

    private static func makeMercator() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-48", variants: ["flat", "globe"]) { variant in
            // EPSG:3857: x = Rλ, y = R ln tan(π/4 + φ/2), in the unit square y = 1/2 − y/(2πR)
            for lat in [-60.0, 0, 30, 45, 80] {
                let angle: Double = Double.pi / 4 + lat * Double.pi / 360
                let expected: Double = 0.5 - log(tan(angle)) / (2 * Double.pi)
                let actual = variant == "flat" ? Double(WebMercator.unitPoint(Coordinate(latitude: lat, longitude: 90)).y) : GlobeGeometry.mercatorY(lat)
                try expect(abs(actual - expected) < 1e-12, "y at \(lat)°: \(actual), the source \(expected)")
            }
            if variant == "flat" {
                try expect(WebMercator.unitPoint(Coordinate(latitude: 0, longitude: 90)).x, 0.75, "x at 90° E")
            } else {
                let size = CGSize(width: 960, height: 640)
                let camera = MapCamera(center: Coordinate(latitude: 40, longitude: 10), zoom: GlobeProjection.flatZoom(for: size))
                let p = GlobeProjection(camera: camera, size: size).point(for: Coordinate(latitude: 42, longitude: 12))
                let q = MapViewport(camera: camera, size: size).point(for: Coordinate(latitude: 42, longitude: 12))
                try expect(hypot(p.x - q.x, p.y - q.y) < 1e-6, "the globe at the flat zoom places as Web Mercator: \(p) \(q)")
                try expect(try B8.text("OfflineMap/GlobeShaders.swift").contains("return (1 - log(tan(lat) + 1 / cos(lat)) / PI) / 2;"), "the shader's formula")
            }
        })
        rows.append(Contract("B8-49", variants: ["flat", "globe", "writer"]) { variant in
            // Inverse: φ = π/2 − 2 atan(e^(−y/R))
            let y = 0.2
            let power: Double = -(0.5 - y) * 2 * Double.pi
            let radians: Double = Double.pi / 2 - 2 * atan(exp(power))
            let expected: Double = radians * 180 / Double.pi
            switch variant {
            case "flat":
                try expect(abs(WebMercator.coordinate(unit: CGPoint(x: 0.5, y: y)).latitude - expected) < 1e-9, "latitude at y 0.2")
            case "globe":
                let size = CGSize(width: 960, height: 640)
                let camera = MapCamera(center: Coordinate(latitude: 40, longitude: 10), zoom: GlobeProjection.flatZoom(for: size))
                let at = MapViewport(camera: camera, size: size).point(for: Coordinate(latitude: 41, longitude: 11))
                let back = try XCTUnwrap(GlobeProjection(camera: camera, size: size).coordinate(at: at))
                try expect(abs(back.latitude - 41) < 1e-6 && abs(back.longitude - 11) < 1e-6, "the globe's inverse at the flat zoom: \(back)")
            default:
                let out = try B8.python(#"print(repr(b.tile_to_lat_lon(0, 0, 0, 4096, 0, 0.2 * 4096)[0]))"#)
                try expect(abs((Double(out) ?? 0) - expected) < 1e-9, "the builder's latitude at y 0.2: \(out)")
            }
        })
        rows.append(Contract("B8-50", variants: ["flat", "globe", "writer"]) { variant in
            // A square world: y = ±π, φ = atan(sinh π) = 85.0511287798066°
            let limit = atan(sinh(Double.pi)) * 180 / .pi
            switch variant {
            case "flat":
                try expect(abs(WebMercator.maxLatitude - limit) < 1e-12, "the flat map's limit")
                try expect(abs(WebMercator.unitPoint(Coordinate(latitude: 89, longitude: 0)).y) < 1e-12, "held at the edge")
            case "globe":
                try expect(try B8.text("OfflineMap/GlobeShaders.swift").contains("constant float MAX_LAT = 85.0511287798;"), "the shader's limit")
                try expect(GlobeProjection.maxCenterLatitude, 85, "the globe's centre held within ±85° (the app's choice)")
            default:
                let out = try B8.python(#"h = open(written([(0, b"x")]), "rb").read(); print(json.dumps(struct.unpack("<4i", h[102:118])))"#)
                try expect(out, "[-1800000000, -850511287, 1800000000, 850511287]", "the bounds, ±\(limit)° × 10⁷ cut")
            }
        })
        rows.append(Contract("B8-51", variants: ["flat", "globe"]) { variant in
            // The world 256 · 2^z wide
            let size = variant == "flat" ? WebMercator.worldSize(zoom: 3)
                : GlobeProjection(camera: MapCamera(center: Coordinate(latitude: 0, longitude: 0), zoom: 3), size: CGSize(width: 800, height: 600)).worldSize
            try expect(size, 2048, "zoom 3")
        })
        rows.append(Contract("B8-52", variants: ["globe"]) { _ in
            // Scale factor sec φ; the sphere's circumference the world's width: R = w / 2π, at the flat zoom w / 2π · sec φ
            let size = CGSize(width: 960, height: 640)
            let far = GlobeProjection(camera: MapCamera(center: Coordinate(latitude: 40, longitude: 0), zoom: 2), size: size)
            try expect(abs(far.radius - far.worldSize / (2 * .pi)) < 1e-9, "far out: w / 2π")
            let flat = GlobeProjection(camera: MapCamera(center: Coordinate(latitude: 40, longitude: 0), zoom: GlobeProjection.flatZoom(for: size)), size: size)
            let secant: Double = 1 / cos(40 * Double.pi / 180)
            let flatRadius: Double = flat.worldSize / (2 * Double.pi) * secant
            try expect(abs(flat.radius - flatRadius) < 1e-6, "flat: w / 2π · sec 40°")
        })
        rows.append(Contract("B8-53", variants: ["globe"]) { _ in
            // The tiles end at ±85.05°: at the flat zoom the globe shows them there as the flat map does
            try await B8.polarBandMatches()
        })
        return rows
    }

    // MARK: Astronomy

    static let astronomy: [Contract] = makeAstronomy()

    private static func makeAstronomy() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-54") { _ in
            // JD 2440587.5 at 1970-01-01 0h UTC; NOAA's getJD for a calendar date
            try expect(Astronomy.julianDay(Date(timeIntervalSince1970: 0)), 2_440_587.5, "the Unix epoch")
            let date = ISO8601DateFormatter().date(from: "2024-06-20T00:00:00Z")!
            try expect(Astronomy.julianDay(date), B8.noaaJD(year: 2024, month: 6, day: 20), "NOAA's getJD, 2024-06-20")
        })
        rows.append(Contract("B8-55") { _ in try B8.sunMatchesNOAA("Julian century (G)") })
        rows.append(Contract("B8-56") { _ in try B8.sunMatchesNOAA("geometric mean longitude (I)") })
        rows.append(Contract("B8-57") { _ in try B8.sunMatchesNOAA("geometric mean anomaly (J)") })
        rows.append(Contract("B8-58") { _ in try B8.sunMatchesNOAA("eccentricity (K)") })
        rows.append(Contract("B8-59") { _ in try B8.sunMatchesNOAA("equation of the centre (L)") })
        rows.append(Contract("B8-60") { _ in try B8.sunMatchesNOAA("true and apparent longitude (M, P)") })
        rows.append(Contract("B8-61") { _ in try B8.sunMatchesNOAA("obliquity (Q, R)") })
        rows.append(Contract("B8-62") { _ in try B8.sunMatchesNOAA("right ascension and declination (S, T)") })
        rows.append(Contract("B8-63") { _ in try B8.sunMatchesNOAA("equation of time (U, V)") })
        rows.append(Contract("B8-64") { _ in
            // The subsolar point: hour angle 0, lon = (720 − minutes − EoT) / 4
            for text in ["2024-06-20T20:51:00Z", "2026-01-03T06:00:00Z", "2025-09-22T12:00:00Z"] {
                let date = ISO8601DateFormatter().date(from: text)!
                let jd = Astronomy.julianDay(date)
                let noaa = B8.noaaSun(jd)
                let minutes = (jd + 0.5 - (jd + 0.5).rounded(.down)) * 1440
                let lon = ((720 - minutes - noaa.eot) / 4 + 540).truncatingRemainder(dividingBy: 360) - 180
                let point = Astronomy.subsolarPoint(at: date)
                try expect(abs(point.longitude - lon) < 1e-9 && abs(point.latitude - noaa.declination) < 1e-9, "\(text): \(point), NOAA \(noaa.declination), \(lon)")
            }
        })
        rows.append(Contract("B8-65") { _ in
            // ERFA gmst82 (IAU 1982), UT1 taken as UTC
            for jd in [2_451_545.0, 2_460_481.37, 2_440_587.5, 2_469_000.8] {
                let erfa = B8.erfaGMST82(jd)
                var d = abs(Astronomy.siderealTime(julianDay: jd) - erfa)
                d = min(d, 360 - d)
                try expect(d < 1e-6, "GMST at JD \(jd): \(Astronomy.siderealTime(julianDay: jd)), ERFA \(erfa)")
            }
        })
        rows.append(Contract("B8-66") { _ in
            // ERFA prec76 from J2000: ζ, z, θ
            for jd in [2_460_481.37, 2_415_020.0, 2_488_070.0] {
                try expect(B8.maxDifference(Astronomy.precession(julianDay: jd), B8.erfaPmat76(jd)) < 1e-12, "precession at JD \(jd)")
            }
        })
        rows.append(Contract("B8-67") { _ in
            // R3(−z) · R2(θ) · R3(−ζ), with ERFA's rz and ry
            let a = 0.3
            try expect(B8.maxDifference(Astronomy.rotationZ(a), B8.erfaRz(a)) < 1e-15, "rz")
            try expect(B8.maxDifference(Astronomy.rotationY(a), B8.erfaRy(a)) < 1e-15, "ry")
            try expect(B8.maxDifference(Astronomy.precession(julianDay: 2_470_000), B8.erfaPmat76(2_470_000)) < 1e-12, "the product")
        })
        rows.append(Contract("B8-68") { _ in
            // Earth-fixed from J2000: R3(GMST) × precession
            let date = ISO8601DateFormatter().date(from: "2026-12-09T18:30:00Z")!
            let jd = Astronomy.julianDay(date)
            let expected = B8.erfaRz(B8.erfaGMST82(jd) * .pi / 180) * B8.erfaPmat76(jd)
            try expect(B8.maxDifference(Astronomy.celestialToEarth(at: date), expected) < 1e-9, "celestialToEarth")
        })
        rows.append(Contract("B8-73") { _ in
            // Meeus' chapter and equation numbers as GlobeMath.swift cites them (unverified: the book wasn't available)
            let source = try B8.text("OfflineMap/GlobeMath.swift")
            for cited in ["Algorithms, ch. 25 and 28", "(Meeus 12.4)", "(Meeus 21.2 to 21.4", "(Meeus 28.3"] {
                try expect(source.contains(cited), "GlobeMath.swift cites \(cited)")
            }
        })
        return rows
    }

    // MARK: OSMF attribution

    static let attribution: [Contract] = makeAttribution()

    private static func makeAttribution() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B8-69") { _ in
            // "© OpenStreetMap" (an accepted historical form), in a corner of the map
            try expect(try B8.text("OfflineMap/MapView.swift").contains(#"Text(verbatim: "© OpenStreetMap")"#), "the credit's words")
            try expect(try B8.text("OfflineMap/MapChrome.swift").contains(".overlay(alignment: .bottomTrailing) {\n                MapAttribution("), "in the bottom corner")
        })
        rows.append(Contract("B8-70") { _ in
            // A link to openstreetmap.org/copyright; the origin and licence reachable
            try expect(MapAttribution.copyrightPage.absoluteString, "https://www.openstreetmap.org/copyright", "the link")
            try expect(try B8.text("OfflineMap/MapView.swift").contains(#"Text("Map data © OpenStreetMap contributors")"#), "the credit in full")
        })
        rows.append(Contract("B8-71") { _ in
            // Collapsed after five seconds or on interaction; then an (i) in the corner
            let chrome = try B8.text("OfflineMap/MapChrome.swift"), view = try B8.text("OfflineMap/MapView.swift")
            try expect(chrome.contains("try? await Task.sleep(for: .seconds(5))\n            withAnimation(Motion.animation) { attributionCollapsed = true }"), "after 5 s")
            try expect(chrome.contains("surface(keepFree(in: size)) { withAnimation(Motion.animation) { attributionCollapsed = true } }"), "on the first interaction")
            try expect(view.contains(#"Image(systemName: "info.circle")"#), "the (i)")
        })
        rows.append(Contract("B8-72") { _ in
            // The guidelines have no "small map" rule: collapsing is allowed for every interactive map
            let view = try B8.text("OfflineMap/MapView.swift")
            try expect(!view.contains("small map"), "MapView.swift cites no small-map rule")
            try expect(view.contains("as they allow for every interactive map"), "it names the rule it follows")
        })
        return rows
    }
}

final class B8MapGlobeContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B8Contracts.rows)
    }
}

// MARK: - Helpers

enum B8 {
    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func text(_ path: String) throws -> String {
        try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8)
    }

    static func error(_ body: () throws -> PMTilesArchive) -> PMTilesArchive.ArchiveError? {
        do { _ = try body(); return nil } catch { return error as? PMTilesArchive.ArchiveError }
    }

    // MARK: Archives

    static func pack(_ data: Data, _ compression: UInt8) -> Data { compression == 2 ? OfflineMapTests.gzip(data) : data }

    /// A PMTiles v3 archive: tiles by id, compressed as `tiles` says, the root
    /// directory through `leafLevels` levels of leaves (or two leaves side by side).
    static func archive(_ tiles: [(id: UInt64, run: UInt64, data: Data)], internal ic: UInt8 = 2, tiles tc: UInt8 = 2, type tt: UInt8 = 1,
                        minZoom: UInt8 = 0, maxZoom: UInt8 = 7, leafLevels: Int = 0, twoLeaves: Bool = false,
                        zeroLength: Bool = false, metadata: String = #"{"name":"test"}"#) -> Data {
        var blob = Data(), entries: [(id: UInt64, run: UInt64, length: UInt64, offset: UInt64)] = []
        for t in tiles {
            let packed = pack(t.data, tc)
            entries.append((t.id, t.run, zeroLength ? 0 : UInt64(packed.count), UInt64(blob.count)))
            blob += packed
        }
        var leaves = Data(), root: Data
        if twoLeaves {
            var rootEntries: [(id: UInt64, run: UInt64, length: UInt64, offset: UInt64)] = []
            for entry in entries {
                let leaf = pack(OfflineMapTests.directory([entry]), ic)
                rootEntries.append((entry.id, 0, UInt64(leaf.count), UInt64(leaves.count)))
                leaves += leaf
            }
            root = pack(OfflineMapTests.directory(rootEntries), ic)
        } else {
            root = pack(OfflineMapTests.directory(entries), ic)
            for _ in 0..<leafLevels {
                let offset = leaves.count
                leaves += root
                root = pack(OfflineMapTests.directory([(0, 0, UInt64(root.count), UInt64(offset))]), ic)
            }
        }
        let meta = pack(Data(metadata.utf8), ic)
        var header = Data("PMTiles".utf8) + [3]
        let rootOffset = 127, metaOffset = rootOffset + root.count, leafOffset = metaOffset + meta.count, dataOffset = leafOffset + leaves.count
        for v in [rootOffset, root.count, metaOffset, meta.count, leafOffset, leaves.count, dataOffset, blob.count, tiles.count, tiles.count, tiles.count] {
            withUnsafeBytes(of: UInt64(v).littleEndian) { header += $0 }
        }
        header += [1, ic, tc, tt, minZoom, maxZoom]
        header += Data(count: 127 - header.count)
        return header + root + meta + leaves + blob
    }

    /// The tile's coordinates for its id.
    static func zxy(_ id: UInt64) -> (Int, Int, Int) {
        var z = 0, first: UInt64 = 0
        while first + (UInt64(1) << UInt64(2 * z)) <= id { first += UInt64(1) << UInt64(2 * z); z += 1 }
        let n = 1 << z
        for x in 0..<n { for y in 0..<n where PMTilesArchive.tileID(z: z, x: x, y: y) == id { return (z, x, y) } }
        return (z, -1, -1)
    }

    /// Python making 20 000 random tiles up to zoom 10 as `tiles` (the builder
    /// writes them with leaf directories: the root alone wouldn't fit 16 KiB).
    static func randomTiles(seed: Int) -> String {
        """
        import random
        r = random.Random(\(seed))
        tiles = sorted((i, bytes(r.getrandbits(8) for _ in range(r.randint(1, 40)))) for i in r.sample(range(1, 2000000), 20000))
        """
    }

    /// The archive the builder wrote of `randomTiles`, and 40 of them as (z, x, y, bytes).
    static func largeWritten() throws -> (data: Data, samples: [(z: Int, x: Int, y: Int, data: Data)]) {
        let out = try python(randomTiles(seed: 3) + """

        p = written(tiles, 0, 10)
        print(json.dumps([p, [list(b.id_to_zxy(i)) + [t.hex()] for i, t in r.sample(tiles, 40)]]))
        """)
        let parsed = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [Any]
        let path = try XCTUnwrap(parsed?[0] as? String)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let samples = ((parsed?[1] as? [[Any]]) ?? []).map { item -> (z: Int, x: Int, y: Int, data: Data) in
            let hex = item[3] as? String ?? ""
            var bytes: [UInt8] = []
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2)
                bytes.append(UInt8(hex[i..<j], radix: 16) ?? 0)
                i = j
            }
            return (item[0] as? Int ?? -1, item[1] as? Int ?? -1, item[2] as? Int ?? -1, Data(bytes))
        }
        return (try Data(contentsOf: URL(fileURLWithPath: path)), samples)
    }

    nonisolated(unsafe) static var bundledRenderer: MapRenderer?

    /// The pinned map (Vendor/Map), the builder's output.
    static func bundled() throws -> MapRenderer {
        if let bundledRenderer { return bundledRenderer }
        let files = try FileManager.default.contentsOfDirectory(at: OfflineMapTests.mapFolder, includingPropertiesForKeys: nil)
        let map = try XCTUnwrap(files.first { $0.pathExtension == "pmtiles" }, "Scripts/fetch_map.sh puts the map into Vendor/Map")
        let renderer = MapRenderer(archive: try PMTilesArchive(url: map), places: nil)
        bundledRenderer = renderer
        return renderer
    }

    /// Tile `key` of the pinned map drawn in the light palette, 256 × 256.
    static func renderBundled(_ key: TileKey) throws -> CGImage {
        try XCTUnwrap(try bundled().renderTile(key, scale: 1, palette: .light))
    }

    // MARK: Vector tiles

    /// A polygon over the whole tile (0…4096), clockwise (y down).
    static let square: [UInt64] = [9, 0, 0, 26, 8192, 0, 0, 8192, 8191, 0, 15]

    static func feature(_ type: UInt64, _ geometry: [UInt64], tags: [UInt64] = []) -> [UInt8] {
        var f = OfflineMapTests.Proto()
        if !tags.isEmpty { f.bytesField(2, OfflineMapTests.Proto.packed(tags)) }
        f.uint(3, type)
        f.bytesField(4, OfflineMapTests.Proto.packed(geometry))
        return f.bytes
    }

    static func layer(_ name: String, _ features: [[UInt8]], keys: [String] = [], values: [Any] = []) -> [UInt8] {
        var layer = OfflineMapTests.Proto()
        layer.uint(15, 2)
        layer.string(1, name)
        for f in features { layer.bytesField(2, f) }
        for k in keys { layer.string(3, k) }
        for v in values {
            var value = OfflineMapTests.Proto()
            if let s = v as? String { value.string(1, s) } else if let i = v as? Int { value.uint(4, UInt64(i)) }
            layer.bytesField(4, value.bytes)
        }
        layer.uint(5, 4096)
        return layer.bytes
    }

    static func tile(_ layers: [(String, [[UInt8]])], keys: [String] = [], values: [Any] = []) -> Data {
        var tile = OfflineMapTests.Proto()
        for (name, features) in layers { tile.bytesField(3, layer(name, features, keys: keys, values: values)) }
        return Data(tile.bytes)
    }

    /// A tile of land, its earth polygon of kind `kind`.
    static func landTile(kind: String = "earth") -> Data {
        tile([("earth", [feature(3, square, tags: [0, 0])])], keys: ["kind"], values: [kind])
    }

    static func kind(_ data: Data?) -> String? {
        data.flatMap { try? VectorTile(data: $0) }?.layers["earth"]?.features.first?["kind"]?.string
    }

    /// One feature of the given geometry, decoded.
    static func decode(_ geometry: [UInt64], type: UInt64) throws -> VectorTile.Feature {
        var tile = OfflineMapTests.Proto()
        tile.bytesField(3, layer("l", [feature(type, geometry)]))
        guard let feature = try VectorTile(data: Data(tile.bytes)).layers["l"]?.features.first else {
            throw ContractViolation(description: "the feature isn't read")
        }
        return feature
    }

    /// The tile `key` drawn by the renderer from `tile` as the archive's zoom 7
    /// tile (0, 0) (`key` at zoom 7 or beyond: (0, 0)), or as its zoom `key.z` tile below that.
    static func render(_ tile: Data, _ key: TileKey) throws -> CGImage {
        let sourceZoom = min(key.z, 7)
        let archive = try PMTilesArchive(data: archive([(PMTilesArchive.tileID(z: sourceZoom, x: 0, y: 0), 1, tile)], maxZoom: UInt8(max(sourceZoom, 7))))
        let renderer = MapRenderer(archive: archive, places: nil)
        return try XCTUnwrap(renderer.renderTile(key, scale: 1, palette: .light))
    }

    struct RGB: Equatable { var r, g, b: Int }

    static func rgb(_ c: MapColor) -> RGB { RGB(r: Int((c.red * 255).rounded()), g: Int((c.green * 255).rounded()), b: Int((c.blue * 255).rounded())) }

    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> RGB {
        var bytes = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return RGB(r: Int(bytes[0]), g: Int(bytes[1]), b: Int(bytes[2]))
    }

    // MARK: gzip

    /// "hello" as a stored deflate block (RFC 1951 3.2.4: BFINAL 1, BTYPE 00, LEN, NLEN).
    static let storedHello = stored(Array("hello".utf8))

    static func stored(_ bytes: [UInt8]) -> [UInt8] {
        let n = UInt16(bytes.count)
        return [0x01, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8(~n >> 8)] + bytes
    }

    /// The CRC-32 of RFC 1952 §8's sample code.
    static func rfcCRC(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            c ^= UInt32(byte)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        }
        return c ^ 0xFFFF_FFFF
    }

    /// A gzip member of raw deflate data (stored blocks), its header's flags and optional fields as given.
    static func member(_ deflate: [UInt8], flags: UInt8 = 0, fields: [UInt8] = [], crc: UInt32? = nil, size: UInt32? = nil) -> Data {
        // What the stored blocks hold: each block's LEN bytes after its 5-byte head
        var content: [UInt8] = [], p = 0
        while p + 5 <= deflate.count {
            let n = Int(deflate[p + 1]) | Int(deflate[p + 2]) << 8
            content += deflate[(p + 5)..<(p + 5 + n)]
            p += 5 + n
        }
        var out: [UInt8] = [0x1F, 0x8B, 8, flags, 0, 0, 0, 0, 0, 255] + fields + deflate
        withUnsafeBytes(of: (crc ?? rfcCRC(content)).littleEndian) { out += $0 }
        withUnsafeBytes(of: (size ?? UInt32(content.count)).littleEndian) { out += $0 }
        return Data(out)
    }

    static func read(_ data: Data, _ variant: String) -> String? {
        let out = variant == "decompress" ? Gzip.decompress(data) : Gzip.unpack(data)?.data
        return out.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: The builder

    /// Runs Python code with the builder loaded as `b` and helpers to make layers
    /// (`layer`, `feature`, `SQUARE`, `LINE`) and archives (`written`); its output, trimmed.
    static func python(_ code: String) throws -> String {
        let prelude = """
        import importlib.util, json, os, struct, sys, gzip, tempfile
        sys.dont_write_bytecode = True
        S = \(String(reflecting: repository.appendingPathComponent("Scripts/build_map_data.py").deletingLastPathComponent().path))
        sys.path.insert(0, S)
        spec = importlib.util.spec_from_file_location("build_map_data", os.path.join(S, "build_map_data.py"))
        b = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(b)
        def layer(name, features, keys=(), values=(), extent=4096):
            body = b.varint_bytes((15 << 3) | 0) + b.varint_bytes(2) + b.field_bytes(1, name.encode())
            for f in features: body += b.field_bytes(2, f)
            for k in keys: body += b.field_bytes(3, k.encode())
            for v in values: body += b.field_bytes(4, v)
            return body + b.varint_bytes((5 << 3) | 0) + b.varint_bytes(extent)
        def feature(gtype, geometry, tags=()):
            out = b.field_bytes(2, b"".join(b.varint_bytes(t) for t in tags)) if tags else b""
            return out + b.varint_bytes((3 << 3) | 0) + b.varint_bytes(gtype) + b.field_bytes(4, geometry)
        SQUARE = b"".join(b.varint_bytes(v) for v in (9, 0, 0, 26, 200, 0, 0, 200, 199, 0, 15))
        LINE = b.encode_lines([[(0, 0), (100, 100)]])
        def written(tiles, min_zoom=0, max_zoom=7):
            fd, p = tempfile.mkstemp(suffix=".pmtiles")
            os.close(fd)
            b.write_pmtiles(p, tiles, {"name": "t"}, min_zoom, max_zoom)
            return p
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", prelude + "\n" + code]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let out = output.fileHandleForReading.readDataToEndOfFile(), err = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ContractViolation(description: "the builder's code failed: \(String(decoding: err, as: UTF8.self))")
        }
        return String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: The Sun after NOAA's spreadsheet (row 2's formulas)

    struct NOAASun { var declination, rightAscension, eot: Double }

    static func noaaSun(_ jd: Double) -> NOAASun {
        func rad(_ d: Double) -> Double { d * .pi / 180 }
        func deg(_ r: Double) -> Double { r * 180 / .pi }
        let g: Double = (jd - 2_451_545) / 36_525
        let i: Double = (280.46646 + g * (36000.76983 + g * 0.0003032)).truncatingRemainder(dividingBy: 360)
        let iMod: Double = i < 0 ? i + 360 : i
        let j: Double = 357.52911 + g * (35999.05029 - 0.0001537 * g)
        let k: Double = 0.016708634 - g * (0.000042037 + 0.0000001267 * g)
        let l1: Double = sin(rad(j)) * (1.914602 - g * (0.004817 + 0.000014 * g))
        let l2: Double = sin(rad(2 * j)) * (0.019993 - 0.000101 * g)
        let l3: Double = sin(rad(3 * j)) * 0.000289
        let l: Double = l1 + l2 + l3
        let m: Double = iMod + l
        let p: Double = m - 0.00569 - 0.00478 * sin(rad(125.04 - 1934.136 * g))
        let q: Double = 23 + (26 + (21.448 - g * (46.815 + g * (0.00059 - g * 0.001813))) / 60) / 60
        let r: Double = q + 0.00256 * cos(rad(125.04 - 1934.136 * g))
        let s: Double = deg(atan2(cos(rad(r)) * sin(rad(p)), cos(rad(p))))   // the spreadsheet's ATAN2(x; y)
        let t: Double = deg(asin(sin(rad(r)) * sin(rad(p))))
        let u: Double = tan(rad(r / 2)) * tan(rad(r / 2))
        let v1: Double = u * sin(2 * rad(iMod)) - 2 * k * sin(rad(j))
        let v2: Double = 4 * k * u * sin(rad(j)) * cos(2 * rad(iMod))
        let v3: Double = 0.5 * u * u * sin(4 * rad(iMod)) + 1.25 * k * k * sin(2 * rad(j))
        let v: Double = 4 * deg(v1 + v2 - v3)
        return NOAASun(declination: t, rightAscension: s < 0 ? s + 360 : s, eot: v)
    }

    static func sunMatchesNOAA(_ what: String) throws {
        for jd in [2_451_545.0, 2_460_481.37, 2_460_390.6, 2_461_000.25, 2_430_000.0, 2_480_000.9] {
            let app = Astronomy.sun(julianDay: jd), noaa = noaaSun(jd)
            try expect(abs(app.declination - noaa.declination) < 1e-9, "\(what): declination at JD \(jd): \(app.declination), NOAA \(noaa.declination)")
            try expect(abs(app.rightAscension - noaa.rightAscension) < 1e-9, "\(what): right ascension at JD \(jd): \(app.rightAscension), NOAA \(noaa.rightAscension)")
            try expect(abs(app.equationOfTime - noaa.eot) < 1e-9, "\(what): equation of time at JD \(jd): \(app.equationOfTime), NOAA \(noaa.eot)")
        }
    }

    /// NOAA main.js getJD.
    static func noaaJD(year: Int, month: Int, day: Int) -> Double {
        var y = Double(year), m = Double(month)
        if m <= 2 { y -= 1; m += 12 }
        let a = (y / 100).rounded(.down), b = 2 - a + (a / 4).rounded(.down)
        return (365.25 * (y + 4716)).rounded(.down) + (30.6001 * (m + 1)).rounded(.down) + Double(day) + b - 1524.5
    }

    // MARK: ERFA

    /// gmst82.c, in degrees.
    static func erfaGMST82(_ jd: Double) -> Double {
        let daysec = 86400.0, a = 24110.54841 - daysec / 2, b = 8640184.812866, c = 0.093104, d = -6.2e-6
        let t = (jd - 2_451_545) / 36_525
        let f = daysec * jd.truncatingRemainder(dividingBy: 1)
        let seconds = (a + (b + (c + d * t) * t) * t) + f
        let degrees = (seconds * 15 / 3600).truncatingRemainder(dividingBy: 360)
        return degrees < 0 ? degrees + 360 : degrees
    }

    static func erfaRz(_ psi: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(cos(psi), sin(psi), 0), SIMD3(-sin(psi), cos(psi), 0), SIMD3(0, 0, 1)])
    }

    static func erfaRy(_ theta: Double) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(cos(theta), 0, -sin(theta)), SIMD3(0, 1, 0), SIMD3(sin(theta), 0, cos(theta))])
    }

    /// pmat76.c over prec76.c from J2000 (t0 = 0): rz(−ζ), then ry(θ), then rz(−z), each applied to the matrix.
    static func erfaPmat76(_ jd: Double) -> simd_double3x3 {
        let t = (jd - 2_451_545) / 36_525, tas2r = t * .pi / (180 * 3600), w = 2306.2181
        let zeta = (w + (0.30188 + 0.017998 * t) * t) * tas2r
        let z = (w + (1.09468 + 0.018203 * t) * t) * tas2r
        let theta = (2004.3109 + (-0.42665 - 0.041833 * t) * t) * tas2r
        var r = matrix_identity_double3x3
        r = erfaRz(-zeta) * r
        r = erfaRy(theta) * r
        r = erfaRz(-z) * r
        return r
    }

    static func maxDifference(_ a: simd_double3x3, _ b: simd_double3x3) -> Double {
        var m = 0.0
        for c in 0..<3 { for r in 0..<3 { m = max(m, abs(a[c][r] - b[c][r])) } }
        return m
    }

    // MARK: The globe's polar band

    /// The globe at the flat zoom over Antarctica's edge of the tiles: between
    /// 84° S and 85° S its picture is the flat map's (within 3 of 255 per channel).
    static func polarBandMatches() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }   // without Metal the flat map alone shows
        let r = try GlobeRenderTests.renderer()
        let size = CGSize(width: 960, height: 640)
        for latitude in [-84.0, 84.0] {
            let camera = MapCamera(center: Coordinate(latitude: latitude, longitude: 30), zoom: GlobeProjection.flatZoom(for: size))
            let scene = GlobeScene(camera: camera, size: size, date: Date(timeIntervalSince1970: 1_782_032_400))
            r.textures.prepareAndWait(for: scene)
            let (globe, _) = try XCTUnwrap(r.snapshot(scene))
            let ctx = try XCTUnwrap(MapRenderer.context(width: Int(size.width * 2), height: Int(size.height * 2)))
            ctx.scaleBy(x: 2, y: 2)
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            let viewport = MapViewport(camera: camera, size: size)
            try XCTUnwrap(r.textures.map).draw(viewport, in: ctx, palette: .light, labels: false)
            let flat = try XCTUnwrap(ctx.makeImage())
            let edge = latitude < 0 ? -85.0 : 85.0
            let y0 = Int(min(viewport.point(for: Coordinate(latitude: latitude, longitude: 30)).y, viewport.point(for: Coordinate(latitude: edge, longitude: 30)).y) * 2)
            let y1 = Int(max(viewport.point(for: Coordinate(latitude: latitude, longitude: 30)).y, viewport.point(for: Coordinate(latitude: edge, longitude: 30)).y) * 2)
            let a = rows(globe), b = rows(flat), width = globe.width
            var difference = 0.0, n = 0.0
            for y in max(0, y0 + 2)..<min(globe.height, y1 - 2) {
                for x in 0..<width {
                    let o = (y * width + x) * 4
                    for k in 0..<3 { difference += abs(Double(a[o + k]) - Double(b[o + k])) }
                    n += 3
                }
            }
            try expect(n > 0 && difference / n < 3, "between \(latitude)° and \(edge)° the globe at the flat zoom differs from the flat map by \(difference / max(n, 1)) per channel")
        }
    }

    static func rows(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }
}
