//
//  APIService.swift
//  GigyaSwift
//
//  Created by Shmuel, Sagi on 04/03/2019.
//  Copyright © 2019 Gigya. All rights reserved.
//

import Foundation

final class NetworkProvider {

    var config: GigyaConfig?

    let persistenceService: PersistenceService

    var sessionService: SessionServiceProtocol

    var urlSession = URLSession.sharedInternal

    init(config: GigyaConfig, persistenceService: PersistenceService, sessionService: SessionServiceProtocol) {
        self.config = config
        self.persistenceService = persistenceService
        self.sessionService = sessionService
    }

    func unsignRequest(url: String, model: ApiRequestModel, method: NetworkMethod = .post, completion: @escaping GigyaResponseHandler) {

        doRequest(url: url, model: model, method: method, completion: completion, disableSign: true)
    }

    func dataRequest(model: ApiRequestModel, method: NetworkMethod = .post, completion: @escaping GigyaResponseHandler) {
        let url = makeUrl(with: model.method)
        let disableSign: Bool = verifySignNeeded(model: model)
        
        doRequest(url: url, model: model, method: method, completion: completion, disableSign: disableSign)
    }
    
    private func verifySignNeeded(model: ApiRequestModel) -> Bool {
        return model.params?["regToken"] as? String != nil
    }

    private func doRequest(url: String, model: ApiRequestModel, method: NetworkMethod = .post, completion: @escaping GigyaResponseHandler, disableSign: Bool = false) {

        guard var dataURL = URL(string: url) else {
            DispatchQueue.main.async { completion(nil, NetworkError.createURLRequestFailed) }
            return
        }

        let urlAllowed = NSCharacterSet(charactersIn: GigyaDefinitions.charactersAllowed).inverted

        let newParams = model.params

        dataURL.appendPathComponent(model.method)

        var request: URLRequest = URLRequest(url: dataURL)
        
        if let headers = model.headers {
            headers.forEach { row in
                request.setValue(row.value, forHTTPHeaderField: row.key)
            }
        }
        
        // Add apikey to header
        request.setValue(config?.apiKey, forHTTPHeaderField: "apikey")
        
        request.timeoutInterval = TimeInterval(config?.requestTimeout ?? InternalConfig.Network.requestTimeoutDefult)

        if method == .get && disableSign {
            guard var components = URLComponents(url: dataURL, resolvingAgainstBaseURL: false) else {
                completion(nil, NetworkError.createURLRequestFailed)
                return
            }
            components.queryItems = (newParams ?? [:]).sorted { $0.key < $1.key }.map {
                URLQueryItem(name: $0.key, value: "\($0.value)")
            }
            guard let url = components.url else {
                completion(nil, NetworkError.createURLRequestFailed)
                return
            }
            request.url = url
            request.httpBody = nil
        } else {
            // Encode body request to params
            do {
                let bodyData: [String : Any] = try SignatureUtils.prepareSignature(config: config!, persistenceService: persistenceService, session: disableSign ? nil : sessionService.session, path: model.method, params: newParams ?? [:])

                let bodyDataParmas = bodyData.mapValues { value -> String in
                    return "\(value)"
                }

                let bodyString: String = bodyDataParmas.sorted(by: <).reduce("") { "\($0)\($1.0)=\($1.1.addingPercentEncoding(withAllowedCharacters: urlAllowed) ?? "")&" }

                request.httpBody = bodyString.dropLast().data(using: .utf8)

                GigyaLogger.log(with: self, message: "[Request]:httpBody, jsonData: \(bodyString)")

            } catch {
                GigyaLogger.log(with: self, message: "Error: \(NetworkError.createURLRequestFailed.localizedDescription)")

                completion(nil, NetworkError.createURLRequestFailed)
                return
            }
        }

        // Set the request method type
        request.httpMethod = method.description

        var task: URLSessionDataTask?

        let handler: (Data?, URLResponse?, Error?) -> Void = { [weak config] data, response, error in
            if let headerResponse = response as? HTTPURLResponse, let date = headerResponse.allHeaderFields["Date"] as? String {

                if let dateFromRequest = date.stringToDate() {
                    config?.timestampOffset = dateFromRequest.timeIntervalSince1970 - Date().timeIntervalSince1970
                }
            }
            
            guard error == nil else {
                completion(nil, NetworkError.networkError(error: error!))
                return
            }

            guard let data = data else {
                completion(nil, NetworkError.emptyResponse)
                return
            }

            // Decode json result to Struct
            completion(data as NSData, nil)
        }

        task = urlSession.dataTask(with: request, completionHandler: handler)
        task?.resume()
    }

    private func makeUrl(with path: String) -> String {
        guard let config = self.config else {
            return "https://\(path.split(separator: ".")[0]).\(InternalConfig.General.sdkDomain)"
        }
        
        guard let cname = config.cname else {
            return "https://\(path.split(separator: ".")[0]).\(config.apiDomain)"
        }
        
        let url = config.cnameEnable ? "https://\(cname)": "https://\(path.split(separator: ".")[0]).\(config.apiDomain)"
        return url
    }

    deinit {
        GigyaLogger.log(with: self, message: "deinit")
    }

}
