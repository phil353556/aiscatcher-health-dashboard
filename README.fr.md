# Tableau de bord de santé d'une station AIS-catcher

[🇬🇧 English](README.md) · 🇫🇷 Français

Une page web légère qui affiche la **santé d'une station [AIS-catcher](https://github.com/jvde-github/AIS-catcher)** (récepteurs AIS et ADS-B)
et son **historique** de 1 jour à plusieurs années, avec des **alertes ntfy** facultatives quand l'état de la station change.

Elle lit l'endpoint `/api/v1/health` de la station : elle répond à *« ma station est-elle en bonne santé, et depuis quand ne l'est-elle plus ? »*
Elle complète les outils de statistiques comme [AISSeaStats](https://github.com/Crchlnn/AISSeaStats), qui répondent à *« qu'ai-je reçu ? »*

## Fonctionnalités

- **État de la station** : `ok`, `degraded` (dégradé), `down` (hors service), plus `unknown` (inconnu), déduit du statut AIS et des `issues[]` ouvertes (ex. `rate_low`).
- **Bande de disponibilité** avec le pourcentage de chaque état sur la période choisie (1 à 3650 jours, paramétrable).
- **État actuel** : messages par minute (canaux A/B), âge du dernier message, offset de fréquence (ppm), checks, chaque récepteur (AIS et ADS-B).
- **Tableau des incidents** : code, début, durée, valeur, en cours ou terminé.
- **Graphiques interactifs** : un clic sur une courbe de la légende, ou sur un bouton, la masque. Les choix sont mémorisés dans le navigateur.
- **Langues** : français et anglais, choisis dans une liste déroulante à drapeaux en haut à droite. Ajouter une langue = un fichier JSON.
- **Notifications ntfy** lors d'un changement d'état et au rétablissement (en français ou en anglais).
- **Sobre en ressources** : une tâche cron, `curl` et `jq` sur la machine qui collecte. Pas de base de données, pas de démon, ni librairie JavaScript ni CDN.

## Fonctionnement

```
Hôte AIS-catcher               machine de collecte (cron, chaque minute)             serveur web (PHP)
/api/v1/health  ──(Bearer)──►  collector/collect.sh ──► data/AAAA-MM-JJ.jsonl   ──►  api.php ──► index.html
                                     │                  data/hourly/AAAA-MM-JJ.jsonl
                                     └──► ntfy (au changement d'état)
```

- Une ligne par minute est enregistrée (environ 360 Ko par jour, conservée 30 jours par défaut).
- Chaque jour terminé est agrégé en points horaires (environ 5 Ko par jour, conservés indéfiniment par défaut). Les périodes de plus de 14 jours les utilisent.
- Si l'API ne répond pas ou refuse la clé, une ligne `down` est enregistrée : une station injoignable apparaît donc en panne.

## Prérequis

| Composant | Exigence |
|---|---|
| AIS-catcher | Une version exposant `GET /api/v1/health` (avec `stations[].ais`, `issues[]`) et sa clé d'API (jeton Bearer) |
| Machine de collecte | Linux avec `cron`, `bash`, `curl`, `jq` 1.5 ou plus (`sudo apt install curl jq`) |
| Serveur web | Apache (ou autre) avec PHP 8.0 ou plus. La configuration de référence est un conteneur Docker `php:8.x-apache` |
| Dossier partagé | Le collecteur doit écrire dans le dossier `data/` lu par le serveur web (même machine, ou montage partagé) |
| Navigateur | Tout navigateur récent (JavaScript activé) |
| ntfy (facultatif) | Un serveur ntfy joignable et un topic ; un jeton s'il exige une authentification |

La machine de collecte n'est pas obligatoirement l'hôte AIS-catcher. Collecter depuis une autre machine permet aussi de détecter une panne de l'hôte AIS-catcher lui-même.

## Installation

1. **Site** : copier `aiscatcher-dashboard/` dans la racine web (par exemple `./web/html/` monté dans le conteneur). PHP n'a pas besoin d'y écrire.
2. **Collecteur** : copier `collector/` **hors** de la racine web (il contient la clé d'API), par exemple `~/aiscatcher-collector` :
   ```
   cd ~/aiscatcher-collector
   cp collect.conf.example collect.conf && chmod 600 collect.conf
   nano collect.conf        # KEY, DATA_DIR, URL (et réglages ntfy si souhaité)
   chmod +x collect.sh
   ./collect.sh && tail -n1 <DATA_DIR>/*.jsonl      # test : une ligne doit apparaître
   ```
   `DATA_DIR` est le chemin, vu depuis la machine de collecte, de `aiscatcher-dashboard/data`.
3. **Planifier** avec `crontab -e` :
   ```
   * * * * * /home/<user>/aiscatcher-collector/collect.sh
   ```
4. **Ouvrir** `http://<serveur-web>/aiscatcher-dashboard/`. Les données apparaissent après la première minute.

## Configuration (`collector/collect.conf`)

| Variable | Défaut | Signification |
|---|---|---|
| `KEY` | (obligatoire) | Clé d'API envoyée en `Authorization: Bearer` |
| `DATA_DIR` | (obligatoire) | Dossier où écrire les mesures (le `data/` du site) |
| `URL` | `http://127.0.0.1:8119/api/v1/health` | Endpoint de santé d'AIS-catcher |
| `RAW_KEEP_DAYS` | `30` | Jours de détail à la minute conservés |
| `HOURLY_KEEP_DAYS` | `0` | Jours d'historique horaire conservés (`0` = indéfiniment) |
| `NTFY_URL`, `NTFY_TOPIC` | vide (alertes désactivées) | Serveur et topic ntfy |
| `NTFY_TOKEN` ou `NTFY_USER` + `NTFY_PASS` | vide | Authentification ntfy, si exigée |
| `NTFY_LANG` | `en` | Langue des notifications : `en` ou `fr` |
| `DASHBOARD_URL` | vide | Lien ouvert en touchant une notification |
| `ALERT_CONFIRM` | `3` | Mesures consécutives (1 par minute) avant d'alerter ; ignore les échecs isolés |

Tester les notifications : `./collect.sh --test-ntfy`.

## États de la station

| État | Condition (calculée par `collect.sh` à partir de `/health`) |
|---|---|
| OK | statut AIS `ok` et aucun incident ouvert |
| Dégradé | un incident de niveau `degraded` ouvert (ex. `rate_low`), ou un statut AIS anormal |
| Hors service | un incident de niveau `down`, statut AIS `down`, ou API injoignable / clé refusée |
| Inconnu | statut AIS `unknown` sans incident |
| Pas de mesure | rien d'enregistré (cron arrêté, ou collecteur pas encore installé) |

Chaque case de la bande affiche le **pire** état de son intervalle. Les pourcentages au-dessus de la bande sont calculés sur les mesures reçues.

## Alertes

Une notification est envoyée quand l'état change et reste identique pendant `ALERT_CONFIRM` mesures consécutives, puis au rétablissement.
Elle indique l'ancien état et sa durée, les incidents ouverts (`code`, `since`, `value`) ou « API injoignable », et le débit de messages.
Si ntfy est injoignable, l'envoi est retenté à la mesure suivante. L'état confirmé est mémorisé dans `collector/alert.state`.
Les alertes partent de la machine de collecte : si elle est éteinte ou hors réseau, rien n'est envoyé.

## Ajouter une langue

1. Copier `aiscatcher-dashboard/lang/en.json` en `lang/<code>.json` (par exemple `de.json`) et traduire les valeurs.
2. Renseigner le bloc `_meta` : `name` (affiché dans le menu), `locale` (pour les dates et nombres, ex. `de-DE`) et `flag` (SVG en ligne).
3. Ajouter le code à la liste `LANGS` en haut du script de `index.html`.

Les clés manquantes retombent sur l'anglais. Les textes des notifications sont dans le bloc `case "$NTFY_LANG"` de `collect.sh`.

## Dépannage

- **« Aucune mesure pour le moment »** : lancer `collect.sh` à la main ; vérifier `crontab -l` et les droits sur `DATA_DIR`.
- **Tout est rouge (hors service)** : l'API ne répond pas ou refuse la clé. Tester avec `curl -s -H "Authorization: Bearer $KEY" "<URL>" | jq .`
- **« Aucune mesure récente »** : la tâche cron est arrêtée depuis plus de 3 minutes.
- **Fichiers de données téléchargeables** : `data/.htaccess` n'agit que si Apache autorise `AllowOverride`. Les fichiers ne contiennent pas la clé.
- **Sauvegarde** : copier `data/hourly/` suffit pour conserver l'historique long.

## Arborescence

```
LICENSE                   GNU GPL v3
aiscatcher-dashboard/     site : index.html, api.php, lang/*.json, data/ (écrit par le collecteur)
collector/                collect.sh, collect.conf.example (à garder hors de la racine web)
```

Les dates et noms de fichiers sont en UTC ; la page affiche l'heure du fuseau du navigateur. Les commentaires du code sont en anglais.

## Crédits

Développé par phil353556 avec l'aide de [Claude](https://claude.ai) (Anthropic).
L'auteur a dirigé, testé et déployé le projet.

## Licence

Copyright (C) 2026 Phil353556. Distribué sous la [licence publique générale GNU v3.0 ou ultérieure](LICENSE) (`GPL-3.0-or-later`),
la même famille de licences qu'AIS-catcher et AISSeaStats. Ce programme est fourni **sans aucune garantie**.
