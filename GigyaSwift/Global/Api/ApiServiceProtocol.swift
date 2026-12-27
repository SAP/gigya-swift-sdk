//
//  IOCApiServiceProtocol.swift
//  GigyaSwift
//
//  Created by Shmuel, Sagi on 21/04/2019.
//  Copyright © 2019 Gigya. All rights reserved.
//

import Foundation

public protocol ApiServiceProtocol {
    var networkAdapter: NetworkAdapterProtocol? { get }
    
    init(with requst: NetworkAdapterProtocol, session: SessionServiceProtocol, persistenceService: PersistenceService, reportingService: ReportingService, invalidGMIDEvaluator: InvalidGMIDEvaluator)

    func sendBlocking<T: Codable & Any>(model: ApiRequestModel, responseType: T.Type, completion: @escaping (GigyaApiResult<T>) -> Void)

    func send<T: Codable & Any>(model: ApiRequestModel, responseType: T.Type, completion: @escaping (GigyaApiResult<T>) -> Void)

    func getSDKConfig()
    
    func getSDKConfig(skipRefresh: Bool, completion: @escaping (Bool) -> Void)

}

extension ApiServiceProtocol {
    internal func unsignRequest(url: String, model: ApiRequestModel, method: NetworkMethod = .post, completion: @escaping GigyaResponseHandler) {
        guard let adapter = networkAdapter as? NetworkAdapter else {
            completion(nil, NetworkError.createURLRequestFailed)
            return
        }
        adapter.networkProvider.unsignRequest(url: url, model: model, method: method, completion: completion)
    }
}
