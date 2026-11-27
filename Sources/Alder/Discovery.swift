import Foundation

struct LookupOption {
    let id: Int
    let name: String
}

struct DiscoverPage {
    let titles: [Media]
    let hasMore: Bool
}

struct TMDB {
    let token: String
    let language: String
    let region: String

    private var headers: [String: String] { ["Authorization": "Bearer \(token)"] }
    private var locale: String { language.isEmpty ? Locale.current.identifier.replacingOccurrences(of: "_", with: "-") : language }

    private func lookup(_ path: String, _ query: [String: String] = [:]) async throws -> JSON {
        var url = URLComponents(string: "https://api.themoviedb.org/3/\(path)")!
        let parameters = query.merging(["language": locale]) { first, _ in first }
        url.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return try await Service.accountJSON(url.url!, timeout: 8, headers: headers)
    }

    func options(kind: String) async throws -> (genres: [LookupOption], providers: [LookupOption]) {
        let type = kind == "Movies" ? "movie" : "tv"
        async let genreCall = lookup("genre/\(type)/list")
        async let providersCall = lookup("watch/providers/\(type)", ["watch_region": region])
        let (genres, providers) = try await (genreCall, providersCall)
        let categories = genres.objects("genres").compactMap { line in
            line.text("name").map { LookupOption(id: line.int("id"), name: $0) }
        }
        let priority = { (line: JSON) in line.object("display_priorities")[region] as? Int ?? line.int("display_priority") }
        let services = providers.objects("results").sorted { priority($0) < priority($1) }.compactMap { line -> LookupOption? in
            guard let name = line.text("provider_name"),
                  !["Store", "Channel", "Amazon Video", "JustWatch"].contains(where: name.contains) else { return nil }
            return LookupOption(id: line.int("provider_id"), name: name)
        }
        return (categories, Array(services.prefix(18)))
    }

    func discover(kind: String, genre: Int?, decade: Int?, provider: Int?, sort: String, page: Int,
                  genreNames: [Int: String]) async throws -> DiscoverPage {
        let movie = kind == "Movies"
        let type = movie ? "movie" : "tv"
        let date = movie ? "primary_release_date" : "first_air_date"
        var parameters = ["include_adult": "false", "page": String(page), "sort_by": "popularity.desc"]
        let genres = unique([kind == "Anime" ? 16 : nil, genre].compactMap { $0 }) { $0 }
        if !genres.isEmpty { parameters["with_genres"] = genres.map(String.init).joined(separator: ",") }
        if kind == "Anime" { parameters["with_original_language"] = "ja" }
        if let decade {
            parameters[date + ".gte"] = "\(decade)-01-01"
            parameters[date + ".lte"] = "\(decade + 9)-12-31"
        }
        if let provider {
            parameters["with_watch_providers"] = String(provider)
            parameters["watch_region"] = region
        }
        if sort == "Newest" {
            let today = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
            parameters["sort_by"] = date + ".desc"
            parameters["vote_count.gte"] = "20"
            parameters[date + ".lte"] = min(today, parameters[date + ".lte"] ?? today)
        } else if sort == "Top rated" {
            parameters["sort_by"] = "vote_average.desc"
            parameters["vote_count.gte"] = "300"
        }
        let output = try await lookup("discover/\(type)", parameters)
        let found = output.objects("results")
        let titles: [Media] = await withTaskGroup(of: (Int, Media?).self) { group in
            for (index, row) in found.enumerated() {
                group.addTask {
                    let ids = try? await lookup("\(type)/\(row.int("id"))/external_ids")
                    guard let id = ids?.text("imdb_id") else { return (index, nil) }
                    let label = row.text(movie ? "title" : "name") ?? row.text(movie ? "original_title" : "original_name") ?? id
                    let date = row.text(movie ? "release_date" : "first_air_date") ?? ""
                    let genres = (row["genre_ids"] as? [Int] ?? []).compactMap { genreNames[$0] }
                    var json: JSON = ["id": id, "type": movie ? "movie" : "series", "name": label,
                                      "releaseInfo": String(date.prefix(4)), "genres": genres]
                    json["description"] = row.text("overview")
                    json["poster"] = image(row.text("poster_path"), size: "w342")
                    json["background"] = image(row.text("backdrop_path"), size: "w1280")
                    return (index, Media(json))
                }
            }
            var results: [(Int, Media?)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.compactMap(\.1)
        }
        return DiscoverPage(titles: titles, hasMore: page < output.int("total_pages"))
    }

    func localized(_ media: Media) async -> Media {
        guard !language.isEmpty, !language.hasPrefix("en"), media.id.range(of: #"^tt[0-9]+$"#, options: .regularExpression) != nil else { return media }
        let movie = media.type == "movie"
        guard let data = try? await lookup("find/\(media.id)", ["external_source": "imdb_id"]),
              let result = data.objects(movie ? "movie_results" : "tv_results").first else { return media }
        var record = media.record
        if let name = result.text(movie ? "title" : "name"), name != result.text(movie ? "original_title" : "original_name") {
            record["name"] = name
            record.removeValue(forKey: "logo")
        }
        if let description = result.text("overview") { record["description"] = description }
        if let poster = image(result.text("poster_path"), size: "w342") { record["poster"] = poster }
        if let backdrop = image(result.text("backdrop_path"), size: "w1280"), media.background == nil { record["background"] = backdrop }
        return Media(record, defaultType: media.type, defaultID: media.id) ?? media
    }

    private func image(_ path: String?, size: String) -> String? {
        guard let path, path.hasPrefix("/") else { return nil }
        return "https://image.tmdb.org/t/p/\(size)\(path)"
    }
}
