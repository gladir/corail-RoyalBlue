# corail-RoyalBlue
corail-RoyalBlue est un suite d'utilitaires écrit en Ada. Dans le même ordre d'idée que le projet <a href="https://github.com/gladir/corail">Corail</a> contenant une suite d'utilitaire le projet Corail-RoyalBlue ce veut uniquement des utilitaires proposés pour le langage de programmation Ada. Chaque commande est contenu dans un seul fichier source et n'a aucune dépendance autre que le compilateur.

<h2>Liste des fichiers</h2>

Voici la liste des différents fichiers proposés dans Corail-RoyalBlue :

<table>
		<tr>
			<th>Nom</th>
			<th>Description</th>
		</tr>
		<tr>
			<td><b>gwbasic.adb</b></td>
			<td>Cette commande permet de lancer l'interpréteur GW-BASIC. Il s'agit d'un clone de la commande GWBASIC.PAS de Corail.</td>
		</tr>
</table>

<h2>Compilation</h2>

Le compilateur GNAT (Ada 2012) est nécessaire, sous Linux :

```bash
gnatmake -O2 gwbasic.adb
```

<h2>gwbasic</h2>

```bash
./gwbasic
```

```bash
./gwbasic programme.bas
```

L'instruction `SYSTEM` permet de quitter l'interpréteur.

L'interpréteur fonctionnant dans un terminal, il diffère du GW-BASIC d'origine sur ces points :

* Les modes graphiques (`SCREEN 1, 2, 7, 8 et 9`) sont affichés avec des demi-blocs en couleurs 24 bits sur 80 colonnes et 25 lignes.
* `SOUND`, `BEEP` et `PLAY` respectent les durées, mais sans carte son (`BEEP` émet le signal du terminal).
* Il n'y a pas d'éditeur plein écran : `EDIT` affiche la ligne, qui est ensuite retapée.
* L'imprimante (`LPRINT`, `LLIST`) écrit dans le fichier `LPT1.TXT`.
* `DATE$` et `TIME$` ne modifient pas l'horloge du système.
* Le langage machine (`CALL`, `USR`) n'est pas disponible.
