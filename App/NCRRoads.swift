import Foundation

struct NCRPoint: Equatable {
    let lat: Double
    let lon: Double
    init(_ lat: Double, _ lon: Double) { self.lat = lat; self.lon = lon }
    func distance(_ p: Self) -> Double { hypot((p.lat-lat)*111200,(p.lon-lon)*97500) }
    func bearing(_ p: Self) -> Double { atan2((p.lon-lon)*97500,(p.lat-lat)*111200)*180 / .pi }
}
struct NCRPlace: Decodable {
    let name: String
    let point: NCRPoint
    init(from decoder: Decoder) throws {
        var row = try decoder.unkeyedContainer()
        name = try row.decode(String.self)
        point = try NCRPoint(row.decode(Double.self),row.decode(Double.self))
    }
}
struct NCRPath {
    var points = [NCRPoint]()
    var lights = [Int]()
    var turns = [(Int,String)]()
    var seconds = 0.0
}

struct SignalAhead: Equatable {
    let index: Int
    let metres: Int
    static func next(_ stops: [Double], progress: Double) -> Self? {
        guard let i = stops.firstIndex(where: { $0 > progress }) else { return nil }
        let gap = stops[i] - progress
        guard gap <= 1000 else { return nil }
        return Self(index:i,metres:max(1,Int(gap.rounded())))
    }
}

// A* on directed OSM edges. Only restricted intersections need a separate
// search state for each incoming road. Distances use a Delhi-local projection.
final class NCRRoads {
    static let shared = Bundle.main.url(forResource:"DelhiNCR",withExtension:"bin").flatMap { NCRRoads($0) }
    static let places: [NCRPlace] = {
        guard let url = Bundle.main.url(forResource:"DelhiNCR",withExtension:"json"),
              let data = try? Data(contentsOf:url) else { return [] }
        return (try? JSONDecoder().decode([NCRPlace].self,from:data)) ?? []
    }()
    private let words: [UInt32]
    private let count: Int
    private let links: Int
    private let names: [String]
    private var restrictions = [Int:[Int:Set<Int>]]()
    private let mask = 0x7fffffff
    init?(_ url: URL) {
        guard let data = try? Data(contentsOf:url,options:.mappedIfSafe), data.count > 16,
              data.prefix(4) == Data("NCR1".utf8) else { return nil }
        let header = data.prefix(16).withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        count = Int(header[1]); links = Int(header[2])
        let table = 4 + count*3 + links*2
        let end = table + 3*Int(header[3])
        guard count > 0, end*4 < data.count,
              let labels = try? JSONDecoder().decode([String].self,from:data.suffix(from:end*4)) else { return nil }
        names = labels
        words = data.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self).prefix(end)) }
        for n in stride(from:table,to:end,by:3) {
            restrictions[Int(words[n+1]),default:[:]][Int(words[n]),default:[]].insert(Int(words[n+2]))
        }
    }
    private func point(_ n:Int) -> NCRPoint {
        NCRPoint(Double(words[4+3*n])/1e6,Double(words[5+3*n])/1e6)
    }
    private func first(_ n:Int) -> Int { n == count ? links : Int(words[6+3*n]) & mask }
    private func nearest(_ p:NCRPoint, origin:Bool) -> Int? {
        var closest: Int?
        var best = origin ? 65.0 : 180.0
        for n in 0..<count {
            if abs(Double(words[4+3*n])/1e6-p.lat) > 0.0017 { continue }
            let gap = point(n).distance(p)
            if gap < best && (!origin || first(n)<first(n+1)) { closest = n; best = gap }
        }
        return closest
    }
    private struct Entry {
        let key:Int
        let cost:Double
        let rank:Double
    }
    private struct Queue {
        var heap = [Entry]()
        mutating func insert(_ e:Entry) {
            var i = heap.count
            heap.append(e)
            while i>0 && heap[(i-1)/2].rank>e.rank {
                heap[i]=heap[(i-1)/2]; i=(i-1)/2
            }
            heap[i]=e
        }
        mutating func take() -> Entry? {
            guard let top = heap.first else { return nil }
            let tail = heap.removeLast()
            if heap.isEmpty { return top }
            var i=0
            while i*2+1<heap.count {
                var j=i*2+1
                if j+1<heap.count && heap[j+1].rank<heap[j].rank { j+=1 }
                if heap[j].rank>=tail.rank { break }
                heap[i]=heap[j]; i=j
            }
            heap[i]=tail
            return top
        }
    }
    func route(_ from:NCRPoint, _ to:NCRPoint) -> NCRPath? {
        guard let start=nearest(from,origin:true), let goal=nearest(to,origin:false), start != goal else { return nil }
        let target=point(goal)
        var heap=Queue()
        var best=[start:0.0]
        var previous=[Int:(Int,UInt32)]()
        heap.insert(Entry(key:start,cost:0,rank:0))
        var iterations=0
        while let item=heap.take() {
            iterations+=1
            if iterations % 4096 == 0 && (Task.isCancelled || iterations > 2_000_000) { return nil }
            guard item.cost == best[item.key] else { continue }
            let u=item.key%count
            if u==goal {
                var reversed=[(Int,UInt32)]()
                var key=item.key
                while let (prev,edge)=previous[key] {
                    reversed.append((key%count,edge))
                    key=prev
                }
                reversed.append((start,0))
                return describe(Array(reversed.reversed()), seconds:item.cost)
            }
            let here=point(u)
            let prev=(previous[item.key]?.0 ?? start)%count
            let prohibited=restrictions[u]?[prev]
            for j in first(u)..<first(u+1) {
                let offset=4+3*count+2*j
                let v=Int(words[offset]), edge=words[offset+1]
                if v==prev || prohibited?.contains(v)==true { continue }
                let key=restrictions[v] == nil ? v : (u+1)*count+v
                let p=point(v)
                let cost=item.cost+here.distance(p)*3.6/Double((edge>>24)&127)
                if cost >= (best[key] ?? .infinity) { continue }
                best[key]=cost
                previous[key]=(item.key,edge)
                heap.insert(Entry(key:key,cost:cost,rank:cost+p.distance(target)*3.6/42))
            }
        }
        return nil
    }
    private func describe(_ nodes:[(Int,UInt32)],seconds:Double) -> NCRPath {
        var route=NCRPath()
        route.seconds=seconds
        route.points=nodes.map { point($0.0) }
        var lastLight = -100.0, along=0.0
        for i in nodes.indices {
            let (node,incoming)=nodes[i]
            if i>0 { along+=route.points[i-1].distance(route.points[i]) }
            if words[6+node*3]>>31 != 0 && along-lastLight>35 {
                route.lights.append(i); lastLight=along
            }
            guard i>0, i+1<nodes.count else { continue }
            let outgoing=nodes[i+1].1
            let here=route.points[i]
            var a=i-1,b=i+1
            while a>0 && here.distance(route.points[a])<12 { a-=1 }
            while b+1<nodes.count && here.distance(route.points[b])<12 { b+=1 }
            let delta=here.bearing(route.points[b])-route.points[a].bearing(here)
            let angle=(delta+540).truncatingRemainder(dividingBy:360)-180
            let name=names[Int(outgoing & 0xffffff)]
            let suffix=name.isEmpty ? "" : " onto " + name
            let circle=incoming>>31 != 0, entering=outgoing>>31 != 0
            if circle != entering {
                route.turns.append((i,entering ? "Enter roundabout" : "Exit roundabout"+suffix))
            } else if !circle && first(node+1)-first(node)>1 && abs(angle)>32 {
                let text=abs(angle)>150 ? "Sharp turn" : (angle>0 ? "Turn right" : "Turn left")
                route.turns.append((i,text+suffix))
            } else if !circle && first(node+1)-first(node)>1 && !name.isEmpty && incoming & 0xffffff != outgoing & 0xffffff {
                route.turns.append((i,"Continue straight"+suffix))
            }
        }
        return route
    }
}
