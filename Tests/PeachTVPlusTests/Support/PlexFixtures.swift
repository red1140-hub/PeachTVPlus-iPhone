import Foundation

/// Échantillons JSON Plex (tronqués, fidèles à la forme réelle : `ratingKey` en chaîne, nombres
/// tantôt Int tantôt chaîne). Aucun jeton ni adresse réelle.
enum Fixtures {

    private static func data(_ json: String) -> Data { Data(json.utf8) }

    /// `/hubs` : un hub « hero » avec un item en cours + un item sans `ratingKey` (illisible),
    /// un hub poster avec un type hors périmètre (`clip`) et un hub **sans items**.
    static let plexHubs = data("""
    {"MediaContainer":{"size":3,"Hub":[
      {"hubIdentifier":"home.continue","title":"Continuer à regarder","style":"hero","Metadata":[
        {"ratingKey":"101","type":"movie","title":"Le Film","year":2019,
         "thumb":"/library/metadata/101/thumb/1700","art":"/library/metadata/101/art/1700",
         "duration":7200000,"viewOffset":2880000,"summary":"Un résumé.","rating":7.5},
        {"type":"movie","title":"Sans clé"}
      ]},
      {"hubIdentifier":"movie.recentlyadded","title":"Récemment ajouté — Films","style":"shelf","Metadata":[
        {"ratingKey":102,"type":"movie","title":"Vu","year":"2020","viewCount":1},
        {"ratingKey":"103","type":"clip","title":"Bande-annonce"},
        "pas un objet"
      ]},
      {"hubIdentifier":"movie.vide","title":"Hub vide","style":"shelf"}
    ]}}
    """)

    /// Conteneur vide (bibliothèque vide / aucun hub).
    static let plexEmpty = data("""
    {"MediaContainer":{"size":0}}
    """)

    /// `/library/sections` : movie, show, et une bibliothèque musique à écarter.
    static let plexSections = data("""
    {"MediaContainer":{"size":3,"Directory":[
      {"key":"1","type":"movie","title":"Films"},
      {"key":"2","type":"show","title":"Séries"},
      {"key":"3","type":"artist","title":"Musique"}
    ]}}
    """)

    /// `/library/metadata/101` : distribution + fichier source.
    static let plexMovieMetadata = data("""
    {"MediaContainer":{"size":1,"Metadata":[
      {"ratingKey":"101","type":"movie","title":"Le Film","year":2019,
       "Role":[
         {"id":4001,"filter":"actor=4001","tag":"Alice Martin","role":"Claire","thumb":"/library/metadata/4001/thumb"},
         {"id":4002,"tag":"Bob Roy","role":"Paul"},
         {"tag":"Sans identifiant"}
       ],
       "Media":[{"container":"mkv","Part":[{"key":"/library/parts/42/1700/file.mkv","container":"mkv"}]}]}
    ]}}
    """)

    /// `/library/metadata/200/children` : saisons.
    static let plexSeasons = data("""
    {"MediaContainer":{"size":2,"Metadata":[
      {"ratingKey":"201","type":"season","index":1,"title":"Saison 1","leafCount":8,"thumb":"/library/metadata/201/thumb"},
      {"ratingKey":"202","type":"season","index":2,"title":"Saison 2","leafCount":"10"}
    ]}}
    """)

    /// `/library/metadata/201/children` : épisodes.
    static let plexEpisodes = data("""
    {"MediaContainer":{"size":1,"Metadata":[
      {"ratingKey":"301","type":"episode","index":1,"title":"Pilote","duration":2700000,"viewOffset":600000,
       "thumb":"/library/metadata/301/thumb/1"}
    ]}}
    """)

    /// plex.tv `/api/v2/resources` : un serveur (local + relais), un client à ignorer.
    static let plexResources = data("""
    [
      {"name":"Mon Serveur","clientIdentifier":"abc123","provides":"server,player",
       "connections":[
         {"uri":"https://relay.plex.direct:8443","local":false,"relay":true},
         {"uri":"https://192-168-1-5.abc123.plex.direct:32400","local":true,"relay":false},
         {"uri":"ftp://mauvais.example","local":false,"relay":false}
       ]},
      {"name":"Téléphone","clientIdentifier":"zzz","provides":"client","connections":[]}
    ]
    """)
}
