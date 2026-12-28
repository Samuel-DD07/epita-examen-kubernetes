# Rapport d'examen Kubernetes

## 1. Architecture finale

```mermaid
flowchart LR
    nav[Navigateur] -->|HTTPS| ing[Ingress Controller<br/>TLS]
    ing -->|/| fe[frontend:80]
    ing -->|/api| be[backend:8000]
    be --> pg[(postgres.db)]
    vault[Vault] -.->|comptes dynamiques| pg
    cm[cert-manager] -.->|Secret TLS| ing
    prom[Prometheus] -.->|scrape| be
    prom --> graf[Grafana]
    fb[Fluent Bit] --> os[OpenSearch] --> osd[OpenSearch Dashboards]
```

| Namespace | Contenu |
|---|---|
| `todolist` | frontend et `frontend-sa`, backend, `backend-sa` et son RBAC, Ingress, Issuer et Certificate, ServiceMonitor, PrometheusRule |
| `db` | StatefulSet PostgreSQL, PVC, Service `postgres`, SealedSecret |
| `monitoring` | Prometheus, Grafana, dashboard (ConfigMap) |
| `vault` | Vault |
| `logging` | Fluent Bit, OpenSearch, OpenSearch Dashboards |
| `kube-system` | contrôleur Sealed Secrets |
| `cert-manager`, `ingress-nginx` | cert-manager (installé avec Helm) et l'Ingress Controller (addon Minikube) |

L'accès se fait par `kubectl port-forward` sur https://app.localhost:9443. Le port 8443 était déjà pris sur mon Mac. Le Service de l'Ingress Controller est en NodePort (80:31653 et 443:30581).

## 2. Choix de la base

J'ai pris PostgreSQL. Le sujet propose CockroachDB en option, plus complexe mais distribuée. Je n'ai qu'un noeud Minikube, donc la distribution n'apporterait pas grand-chose. Je n'ai pas fait ce bonus.

J'ai fixé `postgres:17` et pas `latest`, parce que le dossier de données change à partir de la version 18. La base s'appelle `todolist` et non `tpkubernetes`.

## 3. Décisions par phase

### Base de données

Un pod est jetable et ses fichiers disparaissent avec lui. Les données de PostgreSQL sont donc sur un PVC. J'ai écrit une ligne dans la base, supprimé le pod, et le nouveau pod a rebranché le même PVC avec la ligne toujours là.

J'ai choisi un StatefulSet plutôt qu'un Deployment. Il attend la fin de l'ancien pod avant d'en lancer un autre sous le même nom, donc deux PostgreSQL n'écrivent jamais en même temps sur le même disque. Ça ne remplace pas une sauvegarde.

Le backend passe par le nom stable `postgres.db.svc.cluster.local`, car l'IP d'un pod change à chaque remplacement.

Je n'ai pas eu besoin de lancer `resources/init_db.py` à la main : le backend crée la table `items` au démarrage si elle n'existe pas.

Le sujet demande des requests et des limits partout mais ne donne pas de chiffres pour la base. Postgres utilisait environ 40 Mo au pic, j'ai mis 256 Mi demandés et 512 Mi maximum.

Les identifiants sont dans un Secret séparé du Deployment. Je peux partager les manifests sans le mot de passe, et limiter la lecture avec RBAC.

### Backend

Deux sondes. La liveness interroge `/health`, qui dit si le processus tourne. La readiness interroge `/ready`, qui vérifie aussi la base. J'ai coupé Postgres : le backend est passé à `0/1` sans redémarrer, puis est revenu seul à `1/1`. Il ne recevait plus de trafic, mais le relancer n'aurait rien réparé. C'est pour ça que `/ready` ne doit pas servir de liveness.

L'application se connecte avec `todolist_app`, un compte sans droits d'administration. Si le backend est compromis, l'attaquant peut lire et modifier les tâches. Il ne peut ni créer de comptes ni administrer Postgres.

### Frontend et RBAC

La sonde du frontend interroge `/`. Dans la ConfigMap du frontend, `VITE_API_BASE_URL` est sans effet. Le CORS à `*` vient du code fourni par le prof, je n'y ai pas touché.

Le frontend a son propre ServiceAccount, `frontend-sa`, sans aucun rôle et sans jeton monté, vu qu'il n'appelle jamais l'API Kubernetes.

Le backend utilise le ServiceAccount `backend-sa`. Sans Role ni RoleBinding, la création d'un pod était refusée (403). Le Role décrit les droits dans `todolist` et le RoleBinding les donne à `backend-sa`. Ensuite la création marche, mais la suppression de pods et la lecture des Secrets restent refusées.

### Sealed Secrets

Un Secret Kubernetes est encodé en base64, pas chiffré. J'utilise des SealedSecrets : seul le contrôleur, qui garde la clé privée, peut les déchiffrer. Les fichiers chiffrés peuvent donc être versionnés.

### Monitoring

J'ai installé kube-prometheus-stack avec Helm. Un ServiceMonitor dit à Prometheus quel Service interroger. Prometheus collecte et stocke les métriques, Grafana les affiche dans un dashboard de six panneaux chargé depuis une ConfigMap. Le JSON ne nomme pas de datasource, comme celui du sujet, donc Grafana prend celle par défaut, qui est Prometheus. Les composants internes de Minikube ne sont pas supervisés.

Une PrometheusRule évalue des requêtes et signale un problème, sans agir sur le cluster. En coupant PostgreSQL, `BackendNotReady` est passée à l'état « firing », puis est retombée au retour de la base.

![Métriques du backend dans Prometheus](captures/phase2-1-metriques-prometheus.png)

![La cible du ServiceMonitor est à l'état UP](captures/phase2-2-servicemonitor-target-up.png)

![Le dashboard Grafana du backend](captures/phase2-3-dashboard-grafana.png)

![L'alerte BackendNotReady en état firing](captures/phase2-4-alerte-backendnotready-firing.png)

### Vault

Vault ne prête pas un mot de passe existant. Il crée un utilisateur PostgreSQL à la demande, avec des droits limités et une date de fin, puis le supprime. J'ai listé les comptes de la base : deux avant la demande, trois pendant, deux après la révocation.

![Les moteurs de secrets de Vault](captures/phase3-1-vault-moteurs-secrets.png)

Le rôle `ro` dure une heure, 24 heures au maximum, en lecture seule. Depuis un pod `alpine/psql`, `SELECT` marche, `INSERT` et `DELETE` sont refusés.

![Le rôle ro dans Vault](captures/phase3-2-vault-role-ro.png)

![Génération d'identifiants dynamiques](captures/phase3-3-vault-credentials-dynamiques.png)

![Écriture refusée avec le compte en lecture seule](captures/phase3-5-psql-ecriture-refusee.png)

Vault décide qui peut obtenir un compte, PostgreSQL applique ensuite les droits. Le pod se connecte directement à la base, donc un compte déjà délivré marche même si Vault est arrêté. Vault n'empêche pas l'usage d'un identifiant volé, mais il en limite l'effet : durée courte, lecture seule, révocation d'un seul compte sans toucher aux autres.

Pour le bonus d'authentification Kubernetes, un pod s'identifie avec le jeton de son ServiceAccount. Seul `lecteur-db` peut demander un compte `ro`. `backend-sa` est refusé, c'est le moindre privilège.

![Authentification Kubernetes de Vault](captures/phase3-4-vault-auth-kubernetes.png)

### cert-manager et Ingress

Je décris le certificat voulu et cert-manager le fabrique, le range dans un Secret et le remplace avant son expiration (cert-manager v1.22.0, installé avec Helm). Le certificat porte le nom `app.localhost`, dure 90 jours et doit être renouvelé 30 jours avant la fin.

![cert-manager et Ingress installés](captures/phase4-1-cert-manager-et-ingress.png)

![Le certificat et le routage](captures/phase4-2-certificat-et-routage.png)

L'Ingress est une règle : `/api` va vers `backend:8000`, le reste vers `frontend:80`. L'Ingress Controller (ingress-nginx) est le programme qui reçoit le trafic et applique cette règle. Sans lui, l'Ingress n'a aucun effet, en HTTP comme en HTTPS.

Le HTTPS s'arrête à l'Ingress Controller, qui déchiffre puis transmet en HTTP dans le cluster. C'est simple et centralisé, mais le trafic interne n'est pas chiffré. En production, j'ajouterais du TLS sur le backend ou du mTLS avec un service mesh.

J'ai supprimé le Secret TLS : cert-manager l'a recréé en 5 secondes environ, avec un nouveau numéro de série. Ça prouve la recréation automatique, pas le renouvellement à l'échéance.

![Avertissement du navigateur sur le certificat auto-signé](captures/phase4-3-avertissement-auto-signe.png)

![L'application servie en HTTPS](captures/phase4-4-application-https.png)

### Logs

Fluent Bit collecte les logs du frontend et du backend, OpenSearch les stocke et OpenSearch Dashboards les affiche. Les trois sont installés avec Helm dans `logging`.

Fluent Bit est un DaemonSet : il lit les fichiers de logs de chaque noeud, donc il faut un pod par noeud. Sur Minikube il n'y en a qu'un. OpenSearch garde les logs sur un volume persistant de 10 Gi. Dashboards ne fait qu'afficher, donc recréer son pod ne supprime aucun log. J'ai ajouté `DISABLE_INSTALL_DEMO_CONFIG="true"` pour OpenSearch, sans tester ce que ça donne sans.

Le parser découpe chaque ligne en champs (`method`, `path`, `status`), ce qui permet de filtrer par exemple sur `status >= 400`. J'ai provoqué 15 erreurs (9 en 404, 6 en 500) et les 15 sont dans Discover.

![Création de l'index pattern](captures/phase5-1-index-pattern.png)

![Discover avec les logs du backend et du frontend](captures/phase5-2-discover-backend-et-frontend.png)

![Filtre par namespace](captures/phase5-3-filtre-namespace.png)

![Filtre par pod sur le backend, avec les erreurs](captures/phase5-4-filtre-pod-backend-erreurs.png)

![Filtre par pod sur le frontend](captures/phase5-5-filtre-pod-frontend.png)

## 4. CRD utilisés

| CRD | Rôle | Utilisé |
|---|---|---|
| Issuer | Qui signe : `selfsigned-issuer`, limité au namespace `todolist` | oui |
| Certificate | Le certificat demandé pour `app.localhost` | oui |
| CertificateRequest | La demande créée automatiquement à chaque émission | oui, par cert-manager |
| ClusterIssuer | Un Issuer valable pour tout le cluster | non, un seul namespace suffit ici |
| Order, Challenge | Protocole ACME (Let's Encrypt) | non, certificat auto-signé |
| ServiceMonitor | Indique à Prometheus quel Service interroger | oui |
| PrometheusRule | Règles d'alerte | oui |
| SealedSecret | Secret chiffré versionnable | oui |

## 5. Ce que j'ai corrigé dans les fichiers fournis

Révocation Vault : avec le SQL fourni, `DROP ROLE` échouait (erreur 2BP01), car les privilèges par défaut donnés à la création n'étaient pas retirés. Le compte restait dans la base, donc une révocation d'urgence ne le supprimait pas. J'ai ajouté `ALTER DEFAULT PRIVILEGES … REVOKE`.

Alertes : `BackendNotReady` ne pouvait jamais se déclencher, car ses deux métriques n'étaient pas associées sur les bons labels. J'ai ajouté `and on (namespace, pod)`. `HighErrorRate` affichait mal son pourcentage.

Parser uvicorn : `uvicorn_access` ne correspondait pas au format réel des logs du backend, je l'ai corrigé.

Lecture CRI : j'ai ajouté la lecture du format CRI de containerd.

## 6. Limites

Liées à Minikube :

- Un seul noeud. L'index OpenSearch ne peut pas placer son réplica et reste `yellow`, et le DaemonSet de Fluent Bit ne montre pas son intérêt.
- Avec l'addon Minikube, le Service de l'Ingress Controller est en NodePort et non en LoadBalancer. Les ports 80 et 443 de ma machine étant pris, je passe par un `port-forward` sur le port 9443.
- Minikube utilise environ 5 Go de mémoire sur 6.

Les autres :

- Vault tourne en mode dev : tout est en mémoire et la configuration est perdue au redémarrage. En production, il faudrait un stockage persistant et une procédure de déverrouillage.
- Vault se connecte à PostgreSQL avec le superutilisateur `root`. Un compte dédié serait mieux.
- Le backend utilise toujours son compte fixe `todolist_app`, fourni par un SealedSecret. Il n'utilise pas les comptes dynamiques de Vault.
- Le certificat est auto-signé : la connexion est chiffrée, mais aucune autorité reconnue ne vérifie l'identité du serveur, d'où l'alerte du navigateur. En production, Let's Encrypt ou une autorité interne.
- 1 replica partout.
- OpenSearch a son plugin de sécurité désactivé. C'est acceptable en local, pas en production.
- `/metrics` est joignable par l'entrée publique. En production, je le réserverais à Prometheus.
- Seul le namespace `todolist` est collecté. Le filtre par namespace marche mais ne départage rien, le filtre par pod sépare le backend du frontend.
- L'index pattern `todolist*` a été créé hors YAML et doit être refait après une réinstallation.
- Sur deux coupures de la base, le backend a redémarré une fois, car `/health` ne répondait plus à temps. Mon hypothèse, non prouvée : la connexion à PostgreSQL, bloquante et sans délai maximal dans des routes `async`, a figé tout le processus. Il faudrait ajouter un `connect_timeout` et sortir ces appels de la boucle principale.

## 7. Ce que je n'ai pas testé

- La redirection de HTTP vers HTTPS.
- `minikube tunnel`.
- La suppression réelle de l'Ingress Controller.
- Le renouvellement du certificat à l'échéance. Seule la recréation après suppression du Secret est testée.
- Le réimport du JSON du dashboard dans Grafana.
- OpenSearch sans `DISABLE_INSTALL_DEMO_CONFIG`.

Bonus non faits : CockroachDB, le provider Vault pour OpenTofu ou Terraform, Vault PKI. L'authentification Kubernetes de Vault est faite.

## 8. Où trouver quoi

- `manifests/` : tous les manifestes, rangés par composant. Le dashboard exporté est dans `manifests/monitoring/backend.json`.
- `resources/values-*.yaml` : les valeurs Helm (Prometheus, Vault, cert-manager, OpenSearch, Dashboards, Fluent Bit) et leurs fichiers de correctifs.
- `captures/` : les captures citées dans ce rapport.

La clé de déchiffrement Sealed Secrets est transmise à part, hors dépôt.
