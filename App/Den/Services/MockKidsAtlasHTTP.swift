import DenKit
import Foundation

/// The den-atlas a Kid's Home reads under `--mock-kids-home`: one reviewed row per kind of source, and an eligible
/// answer for any title.
struct MockKidsAtlasHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        let body: String? = switch path {
        case "/index/kids-home.json": Self.rows
        case "/index/query.json": #"{"hits":[\#(Self.cards(9_101...9_108, score: 0.9))]}"#
        case "/index/franchise/series/9201.json":
            #"{"franchise":{"id":"f","name":"Mock Friends"},"members":[\#(Self.cards(9_201...9_208))]}"#
        case "/index/filter/all/titles.json":
            #"{"titles":[\#(Self.cards(9_301...9_308))],"total":8,"order":"mock","ignored":[]}"#
        default:
            path.hasPrefix("/index/title/") ? #"{"minimumAge":0,"maturityRatings":[],"eligible":true}"# : nil
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"])!
        return (Data((body ?? "{}").utf8), response)
    }

    private static let rows = #"""
    {"rows":[
      {"id":"stories","title":"Gentle Stories","group":"stories",
       "source":{"kind":"query","query":"gentle stories","minimum_score":0.5}},
      {"id":"friends","title":"Mock Friends","group":"worlds","source":{"kind":"franchise","type":"series","id":9201}},
      {"id":"classics","title":"Cartoon Classics","group":"classics",
       "source":{"kind":"filter","type":"all","selection":["decade:1930|1940"]}}
    ]}
    """#

    private static func cards(_ ids: ClosedRange<Int>, score: Double? = nil) -> String {
        ids.map {
            #"{"type":"series","id":\#($0),"title":"Kids \#($0)","posterPath":"/\#($0).jpg","backdropPath":"/\#($0).jpg""#
                + (score.map { #","score":\#($0)}"# } ?? "}")
        }.joined(separator: ",")
    }
}
