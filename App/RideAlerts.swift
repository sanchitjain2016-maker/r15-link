import AVFoundation
import MapKit

final class RideVoice {
    private let speaker = AVSpeechSynthesizer()
    private var announced = Set<String>()
    init() { speaker.usesApplicationAudioSession = false }
    func reset() {
        speaker.stopSpeaking(at:.immediate)
        announced.removeAll()
    }
    // Stop talking but remember what was said, so a GPS blip does not repeat every prompt.
    func hush() { speaker.stopSpeaking(at:.immediate) }
    func say(_ text:String,key:String,priority:Bool=false) {
        guard !announced.contains(key) else { return }
        if speaker.isSpeaking {
            if !priority { return }
            speaker.stopSpeaking(at:.immediate)
        }
        announced.insert(key)
        let prompt=AVSpeechUtterance(string:text)
        prompt.voice=AVSpeechSynthesisVoice(language:"en-IN") ?? AVSpeechSynthesisVoice(language:"en-US")
        prompt.rate=0.49
        speaker.speak(prompt)
    }
    func update(_ cue:GuidanceFrame,turn:Int,light:SignalAhead?) {
        let d=cue.metres
        if d<=550 {
            let stage=d<=70 ? 0 : d<=220 ? 1 : 2
            let intro=d<20 ? "" : "In \(max(10,(d+5)/10*10)) metres, "
            say(intro+cue.instruction,key:"t\(turn)-\(stage)",priority:true)
        }
        if let light=light,light.metres>45 {
            say("Traffic signal ahead in \((light.metres+5)/10*10) metres",key:"s\(light.index)")
        }
    }
}

// A short, optional MapKit query. Reject estimates for a different road.
final class AheadTraffic {
    private var pending: MKDirections?
    private var last = Date.distantPast
    private var lastProgress = -1000.0
    func stop() {
        pending?.cancel()
        pending=nil
        last = .distantPast
        lastProgress = -1000
    }
    func check(path:[RoadPoint],progress:Double,done:@escaping (String?,String?)->Void) {
        let age=Date().timeIntervalSince(last)
        guard pending == nil, age>75, age>145 || progress-lastProgress>400,
              let end=path.last, end.along-progress>450 else { return }
        let section=path.filter { $0.along>=progress && $0.along<=progress+2000 }
        guard let a=section.first,let b=section.last,b.along-a.along>400 else { return }
        last=Date()
        lastProgress=progress
        let req=MKDirections.Request()
        req.source=MKMapItem(placemark:MKPlacemark(coordinate:a.point.coordinate))
        req.destination=MKMapItem(placemark:MKPlacemark(coordinate:b.point.coordinate))
        req.transportType = .automobile
        req.departureDate=Date()
        let query=MKDirections(request:req)
        pending=query
        query.calculate { [weak self,weak query] response,_ in
            guard let self=self,let query=query,self.pending === query else { return }
            self.pending=nil
            guard let match=response?.routes.first(where: { route in
                guard abs(route.distance-(b.along-a.along))<(b.along-a.along)*0.12,
                      route.polyline.pointCount>1 else { return false }
                let line=route.polyline
                let vertices=line.points()
                for i in stride(from:0,to:section.count,by:max(1,section.count/24)) {
                    let p=section[i].point
                    var near=false
                    for j in 1..<line.pointCount {
                        let x=vertices[j-1],y=vertices[j]
                        let dx=y.x-x.x, dy=y.y-x.y
                        let ratio=((p.x-x.x)*dx+(p.y-x.y)*dy)/max(0.001,dx*dx+dy*dy)
                        let t=max(0,min(1,ratio))
                        if p.distance(to:MKMapPoint(x:x.x+t*dx,y:x.y+t*dy))<32 { near=true; break }
                    }
                    if !near { return false }
                }
                return true
            }) else { done(nil,nil); return }
            let minutes=max(1,Int(ceil(match.expectedTravelTime/60)))
            let km=String(format:"%.1f",match.distance/1000)
            let notice=match.advisoryNotices.first { text in
                ["traffic","congestion","delay","closure","closed","accident","roadwork"].contains { text.localizedCaseInsensitiveContains($0) }
            }
            let text="Next \(km) km · about \(minutes) min"
            done(notice.map { text + "\n" + $0 } ?? text,notice)
        }
    }
}
