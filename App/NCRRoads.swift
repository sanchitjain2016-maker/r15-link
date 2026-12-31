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
extension NCRPlace {
    private static let fuelWords = ["petrol","indian oil","indianoil","bharat petroleum","hindustan petroleum","hp pump","hpcl","bpcl","nayara","jio-bp","jio bp","shell petrol","filling station"]
    // Exact names first, then the nearest. Fuel searches match the pump brands in the map.
    static func search(_ places:[NCRPlace],_ text:String,near:NCRPoint?) -> [NCRPlace] {
        let term=text.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let fuel=["petrol","petrol station","petrol pump","fuel","fuel station","gas station"].contains(term)
        let hits=places.compactMap { place -> (NCRPlace,Int,Double)? in
            let name=place.name.lowercased()
            guard fuel ? fuelWords.contains(where:{ name.contains($0) }) : name.contains(term) else { return nil }
            return (place,!fuel && name==term ? 0 : 1,near.map { $0.distance(place.point) } ?? Double(name.count))
        }
        // One place is often mapped several times, such as each metro gate.
        var results=[NCRPlace]()
        for hit in hits.sorted(by:{ ($0.1,$0.2) < ($1.1,$1.2) }) {
            if results.contains(where:{ $0.name==hit.0.name && $0.point.distance(hit.0.point)<400 }) { continue }
            results.append(hit.0)
            if results.count==15 { break }
        }
        return results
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

// Why a local route could not be made. The navigator retries some of these.
enum NCRPlan {
    case path(NCRPath)
    case arrived, noStart, noGoal, noPath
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
    // The graph stays file-backed. Copying 48 MB into the heap invites iOS to end the app in the background.
    private let file: NSData
    private let words: UnsafePointer<UInt32>
    private let count: Int
    private let links: Int
    private let names: [String]
    private var restrictions = [Int:[Int:Set<Int>]]()
    // Nodes on the main road network. Fenced-off islands can never be routed to.
    private var main = [Bool]()
    private let mask = 0x7fffffff
    init?(_ url: URL) {
        guard let data = try? NSData(contentsOf:url,options:.mappedIfSafe), data.length > 16 else { return nil }
        file = data
        words = data.bytes.assumingMemoryBound(to: UInt32.self)
        guard Data(bytes:data.bytes,count:4) == Data("NCR1".utf8) else { return nil }
        count = Int(words[1]); links = Int(words[2])
        let table = 4 + count*3 + links*2
        let end = table + 3*Int(words[3])
        guard count > 0, end*4 < data.length,
              let labels = try? JSONDecoder().decode([String].self,
                  from:data.subdata(with:NSRange(location:end*4,length:data.length-end*4))) else { return nil }
        names = labels.map { $0.replacingOccurrences(of:";",with:" / ") }
        for n in stride(from:table,to:end,by:3) {
            restrictions[Int(words[n+1]),default:[:]][Int(words[n]),default:[]].insert(Int(words[n+2]))
        }
        main = mainNetwork()
    }
    private func point(_ n:Int) -> NCRPoint {
        NCRPoint(Double(words[4+3*n])/1e6,Double(words[5+3*n])/1e6)
    }
    private func first(_ n:Int) -> Int { n == count ? links : Int(words[6+3*n]) & mask }
    private func target(_ j:Int) -> Int { Int(words[4+3*count+2*j]) }
    private func detail(_ j:Int) -> UInt32 { words[5+3*count+2*j] }
    private func edge(_ u:Int,_ v:Int) -> UInt32? {
        for j in first(u)..<first(u+1) where target(j) == v { return detail(j) }
        return nil
    }
    private func seconds(_ metres:Double,_ edge:UInt32) -> Double { metres*3.6/Double(max(1,(edge>>24)&127)) }

    // Roads that can be both reached from and left for the rest of the network. The
    // extract leaves out expressways, so some one-way stubs lead nowhere.
    private func mainNetwork() -> [Bool] {
        var starts=[UInt32](repeating:0,count:count+1)
        for j in 0..<links { starts[target(j)+1]+=1 }
        for n in 0..<count { starts[n+1]+=starts[n] }
        var fill=starts
        var sources=[UInt32](repeating:0,count:links)
        for u in 0..<count {
            for j in first(u)..<first(u+1) { let v=target(j); sources[Int(fill[v])]=UInt32(u); fill[v]+=1 }
        }
        func reach(_ hub:Int,_ backwards:Bool) -> [Bool] {
            var seen=[Bool](repeating:false,count:count)
            var stack=[hub]
            seen[hub]=true
            while let u=stack.popLast() {
                let range=backwards ? Int(starts[u])..<Int(starts[u+1]) : first(u)..<first(u+1)
                for j in range {
                    let v=backwards ? Int(sources[j]) : target(j)
                    if !seen[v] { seen[v]=true; stack.append(v) }
                }
            }
            return seen
        }
        var result=[Bool](repeating:true,count:count)
        var largest=0
        for attempt in 1...8 {
            let hub=count/9*attempt
            let ahead=reach(hub,false), behind=reach(hub,true)
            let both=zip(ahead,behind).map { $0 && $1 }
            let size=both.reduce(0) { $0+($1 ? 1 : 0) }
            if size>largest { largest=size; result=both }
            if size>count/2 { break }
        }
        return result
    }

    private struct Snap {
        let u:Int, v:Int        // travel along the edge is u to v
        let edge:UInt32
        let reverse:UInt32?     // set when the road also runs v to u
        let point:NCRPoint
        let along:Double        // metres from u
        let length:Double
    }
    // Closest place on a road, not the closest map vertex: straight roads can run 2 km without one.
    private func snap(_ p:NCRPoint, limit:Double, course:Double? = nil) -> Snap? {
        var best=limit
        var found:(Int,Int,UInt32,Double)?
        let latPad=limit/111200, lonPad=limit/97500
        for u in 0..<count where main[u] {
            let from=first(u), to=first(u+1)
            if from==to { continue }
            let a=point(u)
            for j in from..<to {
                let v=target(j)
                if !main[v] { continue }
                let b=point(v)
                if p.lat<min(a.lat,b.lat)-latPad || p.lat>max(a.lat,b.lat)+latPad ||
                    p.lon<min(a.lon,b.lon)-lonPad || p.lon>max(a.lon,b.lon)+lonPad { continue }
                let bx=(b.lon-a.lon)*97500, by=(b.lat-a.lat)*111200
                let px=(p.lon-a.lon)*97500, py=(p.lat-a.lat)*111200
                let norm=bx*bx+by*by
                guard norm>0 else { continue }
                let t=max(0,min(1,(px*bx+py*by)/norm))
                var gap=hypot(px-t*bx,py-t*by)
                guard gap<limit else { continue }
                // Prefer the carriageway that runs the way the bike is moving.
                if let course=course, NCRRoads.turn(from:course,to:a.bearing(b)) > 100 { gap+=20 }
                if gap<best { best=gap; found=(u,v,detail(j),t) }
            }
        }
        guard let (u,v,e,t)=found else { return nil }
        let a=point(u), b=point(v)
        return Snap(u:u,v:v,edge:e,reverse:edge(v,u),
                    point:NCRPoint(a.lat+(b.lat-a.lat)*t,a.lon+(b.lon-a.lon)*t),
                    along:a.distance(b)*t,length:a.distance(b))
    }
    private static func turn(from:Double,to:Double) -> Double {
        abs((to-from+900).truncatingRemainder(dividingBy:360)-180)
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
        if case .path(let path) = plan(from,to) { return path }
        return nil
    }
    func plan(_ from:NCRPoint, _ to:NCRPoint, course:Double? = nil) -> NCRPlan {
        guard let goal=snap(to,limit:400) else { return .noGoal }
        guard let start=snap(from,limit:65,course:course) else { return .noStart }
        if start.point.distance(goal.point)<15 { return .arrived }
        let finish = -1
        let target=goal.point
        var heap=Queue()
        var best=[Int:Double]()
        var previous=[Int:(Int,UInt32)]()
        var seeds=[Int:(Int,UInt32)]()
        // Turning round at the start is allowed but costs time.
        func seed(_ behind:Int,_ node:Int,_ edge:UInt32,_ metres:Double) {
            var cost=seconds(metres,edge)
            if let course=course, NCRRoads.turn(from:course,to:point(behind).bearing(point(node))) > 100 { cost+=30 }
            let key=restrictions[node] == nil ? node : (behind+1)*count+node
            if cost >= (best[key] ?? .infinity) { return }
            best[key]=cost
            seeds[key]=(behind,edge)
            heap.insert(Entry(key:key,cost:cost,rank:cost+point(node).distance(target)*3.6/42))
        }
        seed(start.u,start.v,start.edge,start.length-start.along)
        if let back=start.reverse { seed(start.v,start.u,back,start.along) }
        // Both ends on one road segment.
        let sameWay=start.u==goal.u && start.v==goal.v, opposite=start.u==goal.v && start.v==goal.u
        if sameWay || opposite {
            let goalAlong=sameWay ? goal.along : start.length-goal.along
            let edge=goalAlong>=start.along ? start.edge : start.reverse
            if let edge=edge {
                var direct=NCRPath()
                direct.points=[start.point,goal.point]
                direct.seconds=seconds(abs(goalAlong-start.along),edge)
                return .path(direct)
            }
        }
        var iterations=0
        while let item=heap.take() {
            iterations+=1
            if iterations % 4096 == 0 && (Task.isCancelled || iterations > 2_000_000) { return .noPath }
            guard item.cost == best[item.key] else { continue }
            if item.key==finish {
                guard let last=previous[finish] else { return .noPath }
                // Travelling u to v ends part way along the goal road, so v is a stand-in for the end point.
                let end=last.0%count == goal.u ? goal.v : goal.u
                var reversed:[(Int,UInt32)]=[(end,last.1)]
                var key=last.0
                while let (prev,edge)=previous[key] {
                    reversed.append((key%count,edge))
                    key=prev
                }
                guard let origin=seeds[key] else { return .noPath }
                reversed.append((key%count,origin.1))
                reversed.append((origin.0,0))
                return .path(describe(Array(reversed.reversed()),from:start.point,to:goal.point,seconds:item.cost))
            }
            let u=item.key%count
            let here=point(u)
            let prev=(previous[item.key].map { $0.0%count }) ?? seeds[item.key]?.0 ?? u
            let prohibited=restrictions[u]?[prev]
            func reach(_ v:Int,_ edge:UInt32,_ metres:Double) {
                if v==prev || prohibited?.contains(v)==true { return }
                let cost=item.cost+seconds(metres,edge)
                if cost >= (best[finish] ?? .infinity) { return }
                best[finish]=cost
                previous[finish]=(item.key,edge)
                heap.insert(Entry(key:finish,cost:cost,rank:cost))
            }
            if u==goal.u { reach(goal.v,goal.edge,goal.along) }
            if u==goal.v, let back=goal.reverse { reach(goal.u,back,goal.length-goal.along) }
            for j in first(u)..<first(u+1) {
                let v=self.target(j), edge=detail(j)
                if v==prev || prohibited?.contains(v)==true { continue }
                let key=restrictions[v] == nil ? v : (u+1)*count+v
                let p=point(v)
                let cost=item.cost+seconds(here.distance(p),edge)
                if cost >= (best[key] ?? .infinity) { continue }
                best[key]=cost
                previous[key]=(item.key,edge)
                seeds[key]=nil
                heap.insert(Entry(key:key,cost:cost,rank:cost+p.distance(target)*3.6/42))
            }
        }
        return .noPath
    }
    // Roads that lead into these nodes but cannot be entered from them.
    private func inboundOnly(_ nodes:Set<Int>) -> [Int:Set<Int>] {
        var result=[Int:Set<Int>]()
        guard !nodes.isEmpty else { return result }
        var wanted=[Bool](repeating:false,count:count)
        for n in nodes { wanted[n]=true }
        for u in 0..<count {
            for j in first(u)..<first(u+1) where wanted[target(j)] { result[target(j),default:[]].insert(u) }
        }
        return result
    }
    private func describe(_ nodes:[(Int,UInt32)],from:NCRPoint,to:NCRPoint,seconds:Double) -> NCRPath {
        var route=NCRPath()
        route.seconds=seconds
        route.points=nodes.map { point($0.0) }
        route.points[0]=from
        route.points[nodes.count-1]=to
        var lastLight = -100.0, along=0.0
        var bends=[(Int,Double)]()
        for i in nodes.indices {
            if i>0 { along+=route.points[i-1].distance(route.points[i]) }
            guard i>0, i+1<nodes.count else { continue }
            let node=nodes[i].0
            if words[6+node*3]>>31 != 0 && along-lastLight>35 {
                route.lights.append(i); lastLight=along
            }
            let here=route.points[i]
            var a=i-1,b=i+1
            while a>0 && here.distance(route.points[a])<12 { a-=1 }
            while b+1<nodes.count && here.distance(route.points[b])<12 { b+=1 }
            guard here.distance(route.points[a])>0.5, here.distance(route.points[b])>0.5 else { bends.append((i,0)); continue }
            let delta=here.bearing(route.points[b])-route.points[a].bearing(here)
            bends.append((i,(delta+540).truncatingRemainder(dividingBy:360)-180))
        }
        // A bend with no other road is just the road curving. Only junctions get a prompt.
        let inbound=inboundOnly(Set(bends.filter { abs($0.1)>32 }.map { nodes[$0.0].0 }))
        for (i,angle) in bends {
            let node=nodes[i].0
            let incoming=nodes[i].1, outgoing=nodes[i+1].1
            let ends=[nodes[i-1].0,nodes[i+1].0]
            let name=names[Int(outgoing & 0xffffff)]
            let suffix=name.isEmpty ? "" : " onto " + name
            let circle=incoming>>31 != 0, entering=outgoing>>31 != 0
            let exits=(first(node)..<first(node+1)).contains { !ends.contains(target($0)) }
            let junction=exits || inbound[node]?.contains { !ends.contains($0) } == true
            if circle != entering {
                route.turns.append((i,entering ? "Enter roundabout" : "Exit roundabout"+suffix))
            } else if !circle && junction && abs(angle)>32 {
                let side=angle>0 ? "right" : "left"
                route.turns.append((i,(abs(angle)>150 ? "Sharp " : "Turn ")+side+suffix))
            } else if !circle && exits && !name.isEmpty && incoming & 0xffffff != outgoing & 0xffffff {
                route.turns.append((i,"Continue straight"+suffix))
            }
        }
        return route
    }
}
