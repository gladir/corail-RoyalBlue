--  @name: gwbasic.adb
--  @author: Sylvain Maltais (support@gladir.com)
--  @created: 2026
--  @website(https://www.gladir.com/corail-royalblue)
--  @abstract(Target: GNAT Ada 2012, Linux/Unix)
--
--  Clone de la commande GWBASIC.PAS du projet Corail. Aucune dépendance
--  autre que la bibliothèque standard Ada et la bibliothèque C du système.
--  Compilation : gnatmake -O2 gwbasic.adb

pragma Ada_2012;

with Ada.Calendar;
with Ada.Command_Line;
with Ada.Containers.Indefinite_Ordered_Maps;
with Ada.Containers.Vectors;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Long_Float_Text_IO;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;   use Ada.Strings.Unbounded;
with Ada.Unchecked_Conversion;
with Ada.Unchecked_Deallocation;
with Interfaces;              use Interfaces;
with Interfaces.C;            use Interfaces.C;
with Interfaces.C.Strings;
with System;                  use System;

procedure GWBasic is

   package Math renames Ada.Numerics.Long_Elementary_Functions;
   package Dirs renames Ada.Directories;
   package Env_Vars renames Ada.Environment_Variables;

   Version   : constant String := "0.83";
   Max_Line  : constant := 2000;
   Max_File  : constant := 15;
   Max_Dim   : constant := 8;
   Max_For   : constant := 32;
   Max_Gosub : constant := 100;
   Max_While : constant := 32;
   Max_Parm  : constant := 8;
   Max_Num   : constant Long_Float := 1.701411834604692E+38;
   NUL       : constant Character := ASCII.NUL;
   TAB_Ch    : constant Character := ASCII.HT;
   CR_Ch     : constant Character := ASCII.CR;
   LF_Ch     : constant Character := ASCII.LF;
   FF_Tok    : constant Character := Character'Val (255);

   subtype US is Unbounded_String;

   function "+" (S : String) return US renames To_Unbounded_String;
   function "-" (S : US) return String renames To_String;

   --  Erreur BASIC (le numéro est dans Raised_Code) et fin de l'entrée clavier
   GW_Error    : exception;
   GW_Exit     : exception;
   Raised_Code : Integer := 0;

   procedure Err (N : Integer) is
   begin
      Raised_Code := N;
      raise GW_Error;
   end Err;

   procedure Syn_Err is
   begin
      Err (2);
   end Syn_Err;

   ----------------------------------------------------------------------------
   --  Interface avec la bibliothèque C (terminal et fichiers)
   ----------------------------------------------------------------------------

   function C_Isatty (Fd : int) return int;
   pragma Import (C, C_Isatty, "isatty");
   function C_Read (Fd : int; Buf : System.Address; N : size_t) return long;
   pragma Import (C, C_Read, "read");

   type Poll_Fd is record
      Fd      : int;
      Events  : short;
      Revents : short;
   end record;
   pragma Convention (C, Poll_Fd);

   function C_Poll (P : access Poll_Fd; N : unsigned_long; Ms : int) return int;
   pragma Import (C, C_Poll, "poll");
   function C_System (Cmd : char_array) return int;
   pragma Import (C, C_System, "system");

   --  SIGINT est bloqué puis consulté : aucun gestionnaire n'est nécessaire
   type Sig_Set is array (0 .. 15) of unsigned_long;
   pragma Convention (C, Sig_Set);
   function C_Sigemptyset (S : access Sig_Set) return int;
   pragma Import (C, C_Sigemptyset, "sigemptyset");
   function C_Sigaddset (S : access Sig_Set; Sig : int) return int;
   pragma Import (C, C_Sigaddset, "sigaddset");
   function C_Sigprocmask (How : int; S : access Sig_Set; Old : System.Address) return int;
   pragma Import (C, C_Sigprocmask, "sigprocmask");
   function C_Sigpending (S : access Sig_Set) return int;
   pragma Import (C, C_Sigpending, "sigpending");
   function C_Sigismember (S : access Sig_Set; Sig : int) return int;
   pragma Import (C, C_Sigismember, "sigismember");
   function C_Sigwait (S : access Sig_Set; Sig : access int) return int;
   pragma Import (C, C_Sigwait, "sigwait");

   function C_Fopen (Name, Mode : char_array) return System.Address;
   pragma Import (C, C_Fopen, "fopen");
   function C_Fdopen (Fd : int; Mode : char_array) return System.Address;
   pragma Import (C, C_Fdopen, "fdopen");
   function C_Fclose (F : System.Address) return int;
   pragma Import (C, C_Fclose, "fclose");
   function C_Fflush (F : System.Address) return int;
   pragma Import (C, C_Fflush, "fflush");
   function C_Fgetc (F : System.Address) return int;
   pragma Import (C, C_Fgetc, "fgetc");
   function C_Fread (Buf : System.Address; Sz, N : size_t; F : System.Address) return size_t;
   pragma Import (C, C_Fread, "fread");
   function C_Fwrite (Buf : System.Address; Sz, N : size_t; F : System.Address) return size_t;
   pragma Import (C, C_Fwrite, "fwrite");
   function C_Fseek (F : System.Address; Off : long; Whence : int) return int;
   pragma Import (C, C_Fseek, "fseek");
   function C_Ftell (F : System.Address) return long;
   pragma Import (C, C_Ftell, "ftell");

   type Stat_Vfs is array (0 .. 31) of unsigned_long;
   pragma Convention (C, Stat_Vfs);
   function C_Statvfs (Path : char_array; Buf : access Stat_Vfs) return int;
   pragma Import (C, C_Statvfs, "statvfs");

   TTY_In  : constant Boolean := C_Isatty (0) /= 0;
   TTY_Out : constant Boolean := C_Isatty (1) /= 0;
   Std_Out : constant System.Address := C_Fdopen (1, To_C ("w"));

   SIGINT    : constant := 2;
   Int_Set   : aliased Sig_Set := (others => 0);
   Break_Flag : Boolean := False;

   procedure Block_Sigint (Block : Boolean) is
      R : int;
      pragma Unreferenced (R);
   begin
      R := C_Sigemptyset (Int_Set'Access);
      R := C_Sigaddset (Int_Set'Access, SIGINT);
      --  SIG_BLOCK = 0 et SIG_UNBLOCK = 1 sous Linux
      R := C_Sigprocmask ((if Block then 0 else 1), Int_Set'Access, Null_Address);
   end Block_Sigint;

   --  Vrai après un Ctrl+C ; Break_Flag reste vrai jusqu'à son traitement
   function Break_Requested return Boolean is
      Pending : aliased Sig_Set := (others => 0);
      Sig     : aliased int;
   begin
      if C_Sigpending (Pending'Access) = 0
        and then C_Sigismember (Pending'Access, SIGINT) = 1
        and then C_Sigwait (Int_Set'Access, Sig'Access) = 0
      then
         Break_Flag := True;
      end if;
      return Break_Flag;
   end Break_Requested;

   procedure F_Write (F : System.Address; S : String; OK : out Boolean) is
   begin
      OK := True;
      if S'Length > 0 then
         OK := C_Fwrite (S (S'First)'Address, 1, size_t (S'Length), F)
               = size_t (S'Length);
      end if;
   end F_Write;

   procedure Put_Out (S : String) is
      OK : Boolean;
   begin
      F_Write (Std_Out, S, OK);
   end Put_Out;

   procedure Flush_Out is
      R : int;
      pragma Unreferenced (R);
   begin
      R := C_Fflush (Std_Out);
   end Flush_Out;

   ----------------------------------------------------------------------------
   --  Mots réservés et messages d'erreur
   ----------------------------------------------------------------------------

   --  Les index 1 à 116 correspondent aux jetons $81 à $F4 du GW-BASIC,
   --  128 à 164 aux jetons $FF81 à $FFA5, 165 à 204 aux jetons $FE81 à $FEA8
   --  et 205 à 215 aux jetons $FD81 à $FD8B.
   KW_List : constant String :=
     "END,FOR,NEXT,DATA,INPUT,DIM,READ,LET,GOTO,RUN,IF,RESTORE,GOSUB,RETURN,"
     & "REM,STOP,PRINT,CLEAR,LIST,NEW,ON,WAIT,DEF,POKE,CONT,,,OUT,LPRINT,LLIST,"
     & ",WIDTH,ELSE,TRON,TROFF,SWAP,ERASE,EDIT,ERROR,RESUME,DELETE,AUTO,RENUM,"
     & "DEFSTR,DEFINT,DEFSNG,DEFDBL,LINE,WHILE,WEND,CALL,,,,WRITE,OPTION,"
     & "RANDOMIZE,OPEN,CLOSE,LOAD,MERGE,SAVE,COLOR,CLS,MOTOR,BSAVE,BLOAD,SOUND,"
     & "BEEP,PSET,PRESET,SCREEN,KEY,LOCATE,,TO,THEN,TAB(,STEP,USR,FN,SPC(,NOT,"
     & "ERL,ERR,STRING$,USING,INSTR,,VARPTR,CSRLIN,POINT,OFF,INKEY$,"
     & ",,,,,,,,,,,,,,,AND,OR,XOR,EQV,IMP,MOD,,HELP,SLEEP,CAT,CLR,LTRIM$,"
     & "RTRIM$,TRIM$,,,,,LEFT$,RIGHT$,MID$,SGN,INT,ABS,SQR,RND,SIN,LOG,EXP,COS,"
     & "TAN,ATN,FRE,INP,POS,LEN,STR$,VAL,ASC,CHR$,PEEK,SPACE$,OCT$,HEX$,LPOS,"
     & "CINT,CSNG,CDBL,FIX,PEN,STICK,STRIG,EOF,LOC,LOF,FILES,FIELD,SYSTEM,NAME,"
     & "LSET,RSET,KILL,PUT,GET,RESET,COMMON,CHAIN,DATE$,TIME$,PAINT,COM,CIRCLE,"
     & "DRAW,PLAY,TIMER,ERDEV,IOCTL,CHDIR,MKDIR,RMDIR,SHELL,ENVIRON,VIEW,"
     & "WINDOW,PMAP,PALETTE,LCOPY,CALLS,,,,PCOPY,,LOCK,UNLOCK,CVI,CVS,CVD,MKI$,"
     & "MKS$,MKD$,,,,,EXTERR";
   NK : constant := 215;

   Err_List : constant String :=
     "NEXT sans FOR|Erreur de syntaxe|RETURN sans GOSUB|Plus de DATA|"
     & "Appel de fonction illégal|Dépassement de capacité|Mémoire insuffisante|"
     & "Numéro de ligne indéfini|Indice hors limites|Définition en double|"
     & "Division par zéro|Illégal en mode direct|Types incompatibles|"
     & "Plus d'espace pour les chaînes|Chaîne trop longue|"
     & "Formule de chaîne trop complexe|Impossible de continuer|"
     & "Fonction utilisateur non définie|Pas de RESUME|RESUME sans erreur||"
     & "Opérande manquant|Débordement du tampon de ligne|"
     & "Délai du périphérique dépassé|Défaillance du périphérique|"
     & "FOR sans NEXT|Plus de papier||WHILE sans WEND|WEND sans WHILE|"
     & "|||||||||||||||||||"
     & "Débordement de FIELD|Erreur interne|Mauvais numéro de fichier|"
     & "Fichier introuvable|Mauvais mode de fichier|Fichier déjà ouvert||"
     & "Erreur d'E/S du périphérique|Le fichier existe déjà|||Disque plein|"
     & "Lecture au-delà de la fin|Mauvais numéro d'enregistrement|"
     & "Mauvais nom de fichier||Instruction directe dans le fichier|"
     & "Trop de fichiers|Périphérique non disponible|"
     & "Débordement du tampon de communication|Permission refusée|"
     & "Disque pas prêt|Erreur de support du disque|Fonction avancée|"
     & "Renommage entre disques|Erreur d'accès chemin/fichier|"
     & "Chemin introuvable";

   Msg_Break   : constant String := "Interrompu";
   Msg_At_Line : constant String := " à la ligne ";

   KW : array (1 .. NK) of US;

   procedure Init_Keywords is
      K : Positive := 1;
   begin
      for C of KW_List loop
         if C = ',' then
            K := K + 1;
         else
            Append (KW (K), C);
         end if;
      end loop;
   end Init_Keywords;

   function Err_Text (N : Integer) return String is
      K     : Integer := 1;
      First : Positive := Err_List'First;
   begin
      for I in Err_List'First .. Err_List'Last + 1 loop
         if I > Err_List'Last or else Err_List (I) = '|' then
            if K = N and then I > First then
               return Err_List (First .. I - 1);
            end if;
            K := K + 1;
            First := I + 1;
         end if;
      end loop;
      return "Erreur non imprimable";
   end Err_Text;

   kEND : constant := 1;       kFOR : constant := 2;      kNEXT : constant := 3;
   kDATA : constant := 4;      kINPUT : constant := 5;    kDIM : constant := 6;
   kREAD : constant := 7;      kLET : constant := 8;      kGOTO : constant := 9;
   kRUN : constant := 10;      kIF : constant := 11;      kRESTORE : constant := 12;
   kGOSUB : constant := 13;    kRETURN : constant := 14;  kREM : constant := 15;
   kSTOP : constant := 16;     kPRINT : constant := 17;   kCLEAR : constant := 18;
   kLIST : constant := 19;     kNEW : constant := 20;     kON : constant := 21;
   kWAIT : constant := 22;     kDEF : constant := 23;     kPOKE : constant := 24;
   kCONT : constant := 25;     kOUT : constant := 28;     kLPRINT : constant := 29;
   kLLIST : constant := 30;    kWIDTH : constant := 32;   kELSE : constant := 33;
   kTRON : constant := 34;     kTROFF : constant := 35;   kSWAP : constant := 36;
   kERASE : constant := 37;    kEDIT : constant := 38;    kERROR : constant := 39;
   kRESUME : constant := 40;   kDELETE : constant := 41;  kAUTO : constant := 42;
   kRENUM : constant := 43;    kDEFSTR : constant := 44;  kDEFDBL : constant := 47;
   kLINE : constant := 48;     kWHILE : constant := 49;   kWEND : constant := 50;
   kCALL : constant := 51;     kWRITE : constant := 55;   kOPTION : constant := 56;
   kRANDOMIZE : constant := 57; kOPEN : constant := 58;   kCLOSE : constant := 59;
   kLOAD : constant := 60;     kMERGE : constant := 61;   kSAVE : constant := 62;
   kCOLOR : constant := 63;    kCLS : constant := 64;     kMOTOR : constant := 65;
   kBSAVE : constant := 66;    kBLOAD : constant := 67;   kSOUND : constant := 68;
   kBEEP : constant := 69;     kPSET : constant := 70;    kPRESET : constant := 71;
   kSCREEN : constant := 72;   kKEY : constant := 73;     kLOCATE : constant := 74;
   kTO : constant := 76;       kTHEN : constant := 77;    kTAB : constant := 78;
   kSTEP : constant := 79;     kUSR : constant := 80;     kFN : constant := 81;
   kSPC : constant := 82;      kNOT : constant := 83;     kERL : constant := 84;
   kERR : constant := 85;      kSTRING : constant := 86;  kUSING : constant := 87;
   kINSTR : constant := 88;    kVARPTR : constant := 90;  kCSRLIN : constant := 91;
   kPOINT : constant := 92;    kOFF : constant := 93;     kINKEY : constant := 94;
   kAND : constant := 110;     kOR : constant := 111;     kXOR : constant := 112;
   kEQV : constant := 113;     kIMP : constant := 114;    kMOD : constant := 115;
   kHELP : constant := 117;    kSLEEP : constant := 118;  kCAT : constant := 119;
   kCLR : constant := 120;     kLTRIM : constant := 121;  kTRIM : constant := 123;
   kLEFT : constant := 128;    kRIGHT : constant := 129;  kMID : constant := 130;
   kRND : constant := 135;     kFRE : constant := 142;    kLEN : constant := 145;
   kVAL : constant := 147;     kHEX : constant := 153;    kPEN : constant := 159;
   kSTRIG : constant := 161;   kFILES : constant := 165;  kFIELD : constant := 166;
   kSYSTEM : constant := 167;  kNAME : constant := 168;   kLSET : constant := 169;
   kRSET : constant := 170;    kKILL : constant := 171;   kPUT : constant := 172;
   kGET : constant := 173;     kRESET : constant := 174;  kCOMMON : constant := 175;
   kCHAIN : constant := 176;   kDATE : constant := 177;   kTIME : constant := 178;
   kPAINT : constant := 179;   kCOM : constant := 180;    kCIRCLE : constant := 181;
   kDRAW : constant := 182;    kPLAY : constant := 183;   kTIMER : constant := 184;
   kERDEV : constant := 185;   kIOCTL : constant := 186;  kCHDIR : constant := 187;
   kMKDIR : constant := 188;   kRMDIR : constant := 189;  kSHELL : constant := 190;
   kENVIRON : constant := 191; kVIEW : constant := 192;   kWINDOW : constant := 193;
   kPMAP : constant := 194;    kPALETTE : constant := 195; kLCOPY : constant := 196;
   kCALLS : constant := 197;   kPCOPY : constant := 201;  kLOCK : constant := 203;
   kUNLOCK : constant := 204;  kMKI : constant := 208;
   kEXTERR : constant := 215;

   ----------------------------------------------------------------------------
   --  Utilitaires de texte
   ----------------------------------------------------------------------------

   function Is_Digit (C : Character) return Boolean is (C in '0' .. '9');
   function Is_Alpha (C : Character) return Boolean is (C in 'A' .. 'Z');
   function Is_Name (C : Character) return Boolean is
     (C in 'A' .. 'Z' or else C in '0' .. '9' or else C = '.');
   function Is_Type (C : Character) return Boolean is
     (C = '%' or else C = '!' or else C = '#' or else C = '$');

   function Up (C : Character) return Character is
     (if C in 'a' .. 'z' then Character'Val (Character'Pos (C) - 32) else C);

   function Upper (S : String) return String is
      R : String := S;
   begin
      for C of R loop
         C := Up (C);
      end loop;
      return R;
   end Upper;

   --  Caractère à la position P (à partir de 0), NUL hors de la chaîne
   function At0 (S : String; P : Integer) return Character is
     (if P >= 0 and then P < S'Length then S (S'First + P) else NUL);

   --  Sous-chaîne à partir de la position Start (à partir de 0), bornée
   function Sub (S : String; Start : Integer; Len : Integer := 100_000) return String is
      A : constant Integer := Integer'Max (Start, 0);
      L : constant Integer := Integer'Max (0, Integer'Min (Len, S'Length - A));
   begin
      if L = 0 then
         return "";
      end if;
      return R : constant String (1 .. L) := S (S'First + A .. S'First + A + L - 1) do
         null;
      end return;
   end Sub;

   function Rep (C : Character; N : Integer) return String is
      R : constant String (1 .. Integer'Max (0, Integer'Min (255, N))) := (others => C);
   begin
      return R;
   end Rep;

   function LT (S : String) return String is
   begin
      for I in S'Range loop
         if S (I) /= ' ' and then S (I) /= TAB_Ch then
            return S (I .. S'Last);
         end if;
      end loop;
      return "";
   end LT;

   function RT (S : String) return String is
   begin
      for I in reverse S'Range loop
         if S (I) /= ' ' and then S (I) /= TAB_Ch then
            return S (S'First .. I);
         end if;
      end loop;
      return "";
   end RT;

   function Img (N : Long_Long_Integer) return String is
      S : constant String := Long_Long_Integer'Image (N);
   begin
      return (if N < 0 then S else S (S'First + 1 .. S'Last));
   end Img;

   function Img2 (N : Integer) return String is
     ((if N < 10 then "0" else "") & Img (Long_Long_Integer (N)));

   function Num_Base (L, B : Long_Long_Integer) return String is
      Digit : constant String := "0123456789ABCDEF";
      R     : US;
      V     : Long_Long_Integer := L;
   begin
      loop
         Insert (R, 1, (1 => Digit (Integer (V mod B) + 1)));
         V := V / B;
         exit when V = 0;
      end loop;
      return -R;
   end Num_Base;

   ----------------------------------------------------------------------------
   --  Nombres
   ----------------------------------------------------------------------------

   function Floor (X : Long_Float) return Long_Float renames Long_Float'Floor;

   function Round_I (X : Long_Float) return Long_Long_Integer is
   begin
      if X > 9.0E18 then
         return Long_Long_Integer'Last;
      elsif X < -9.0E18 then
         return Long_Long_Integer'First;
      elsif X >= 0.0 then
         return Long_Long_Integer (Long_Float'Truncation (X + 0.5));
      else
         return -Long_Long_Integer (Long_Float'Truncation (0.5 - X));
      end if;
   end Round_I;

   function Sng (X : Long_Float) return Long_Float is (Long_Float (Float (X)));

   function C_Int (X : Long_Float) return Integer is
   begin
      if not (X > -32768.5 and X < 32767.5) then
         Err (6);
      end if;
      return Integer (Round_I (X));
   end C_Int;

   function Word (X : Long_Float) return Integer is
     (Integer (Round_I (X) mod 65536));

   --  Chiffres et exposant de |X| avec 18 chiffres : X = D(1).D(2..) x 10^E
   procedure Digits_Of (X : Long_Float; D : out String; E : out Integer) is
      Buf : String (1 .. 40);
      Dot : Natural;
      Ep  : Natural;
   begin
      Ada.Long_Float_Text_IO.Put (Buf, X, Aft => 17, Exp => 4);
      Dot := Ada.Strings.Fixed.Index (Buf, ".");
      Ep  := Ada.Strings.Fixed.Index (Buf, "E");
      D := Buf (Dot - 1) & Buf (Dot + 1 .. Ep - 1);
      E := Integer'Value (Buf (Ep + 1 .. Buf'Last));
   end Digits_Of;

   --  Conversion d'un nombre en texte selon les règles du GW-BASIC : 7 chiffres
   --  en simple précision, 16 en double précision.
   function Num_To_Str (Value : Long_Float; T : Character) return String is
      Neg : constant Boolean := Value < 0.0;
      X   : constant Long_Float := abs Value;
      Sg  : constant String := (if Neg then "-" else " ");
   begin
      if T = '%' then
         return Sg & Img (Round_I (X));
      elsif X = 0.0 then
         return Sg & "0";
      end if;
      declare
         P    : constant Positive := (if T = '#' then 16 else 7);
         All_D : String (1 .. 18);
         D    : String (1 .. 16);
         E    : Integer;
         N    : Natural;
         K    : Integer;
      begin
         Digits_Of (X, All_D, E);
         D (1 .. P) := All_D (1 .. P);
         if All_D (P + 1) >= '5' then
            N := P;
            while N >= 1 and then D (N) = '9' loop
               D (N) := '0';
               N := N - 1;
            end loop;
            if N = 0 then
               D (1) := '1';
               E := E + 1;
            else
               D (N) := Character'Succ (D (N));
            end if;
         end if;
         N := P;
         while N > 1 and then D (N) = '0' loop
            N := N - 1;
         end loop;
         K := E + 1;
         if K > P or else (K <= 0 and then N - K > P) then
            return Sg & D (1) & (if N > 1 then "." & D (2 .. N) else "")
              & (if T = '#' then "D" else "E") & (if K < 1 then "-" else "+")
              & Img2 (abs (K - 1));
         elsif K <= 0 then
            return Sg & "." & Rep ('0', -K) & D (1 .. N);
         elsif N <= K then
            return Sg & D (1 .. N) & Rep ('0', K - N);
         else
            return Sg & D (1 .. K) & "." & D (K + 1 .. N);
         end if;
      end;
   end Num_To_Str;

   --  Nombre avec un nombre fixe de décimales (PRINT USING)
   function Fixed_Str (X : Long_Float; Aft : Natural) return String is
      Buf : String (1 .. 400);
   begin
      if Aft = 0 then
         declare
            S : constant String :=
              Fixed_Str (Long_Float'Rounding (X), 1);
         begin
            return S (S'First .. S'Last - 2);
         end;
      end if;
      Ada.Long_Float_Text_IO.Put (Buf, X, Aft => Aft, Exp => 0);
      return Ada.Strings.Fixed.Trim (Buf, Ada.Strings.Both);
   end Fixed_Str;

   ----------------------------------------------------------------------------
   --  Valeurs, variables et tableaux
   ----------------------------------------------------------------------------

   type Cell is record
      N : Long_Float := 0.0;
      S : US;
   end record;

   package Cell_Vectors is new Ada.Containers.Vectors (Natural, Cell);

   --  Ensemble de cellules : les variables simples (numéro 0) ou un tableau
   type Dim_Array is array (1 .. Max_Dim) of Integer;
   type Store is record
      T     : Character := '!';
      NDim  : Natural := 0;
      Dim   : Dim_Array := (others => 0);
      Count : Natural := 0;
      D     : Cell_Vectors.Vector;
   end record;
   type Store_Access is access all Store;
   procedure Free_Store is new Ada.Unchecked_Deallocation (Store, Store_Access);

   package Store_Vectors is new Ada.Containers.Vectors (Natural, Store_Access);
   package Name_Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, Natural);
   package Str_Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, String);

   --  Référence à une variable ou à un élément de tableau
   type Ref is record
      Sid : Natural := 0;
      Idx : Natural := 0;
      T   : Character := '!';
   end record;

   Stores     : Store_Vectors.Vector;
   Var_Names  : Name_Maps.Map;
   Arr_Names  : Name_Maps.Map;

   function Store_Of (R : Ref) return Store_Access is
      S : constant Store_Access := Stores.Element (R.Sid);
   begin
      if S = null or else R.Idx >= Natural (S.D.Length) then
         Err (5);
      end if;
      return S;
   end Store_Of;

   function Get_Num (R : Ref) return Long_Float is (Store_Of (R).D.Element (R.Idx).N);
   function Get_Str (R : Ref) return US is (Store_Of (R).D.Element (R.Idx).S);

   procedure Set_Num (R : Ref; X : Long_Float) is
   begin
      Store_Of (R).D.Reference (R.Idx).N := X;
   end Set_Num;

   procedure Set_Str (R : Ref; X : US) is
   begin
      Store_Of (R).D.Reference (R.Idx).S := X;
   end Set_Str;

   procedure Store_Num (R : Ref; X : Long_Float) is
   begin
      if R.T = '%' then
         Set_Num (R, Long_Float (C_Int (X)));
      elsif R.T = '!' then
         Set_Num (R, Sng (X));
      else
         Set_Num (R, X);
      end if;
   end Store_Num;

   ----------------------------------------------------------------------------
   --  État de l'interpréteur
   ----------------------------------------------------------------------------

   type Line_Rec is record
      Num  : Integer;
      Text : US;
   end record;
   package Line_Vectors is new Ada.Containers.Vectors (Positive, Line_Rec);
   Prog : Line_Vectors.Vector;

   function Line_Count return Natural is (Natural (Prog.Length));
   function Num_Of (I : Positive) return Integer is (Prog.Element (I).Num);
   function Text_Of (I : Positive) return String is (-Prog.Element (I).Text);

   --  Ligne en cours d'exécution (positions à partir de 0)
   CL          : String (1 .. 256);
   CL_Len      : Natural := 0;
   Direct_Line : US;
   Edit_Buf    : US;
   C_Pos, Cur_Ptr, Stmt_Ptr, Stmt_Pos : Natural := 0;
   Force_Line  : Integer := -1;
   Err_Num, Err_Lin, On_Err_Line : Integer := 0;
   In_Handler  : Boolean := False;
   Res_Ptr, Res_Pos : Natural := 0;
   Jumped, Stop_Exec, Terminated, Tron, Key_Function : Boolean := False;
   Cont_Ok, Cont_Jump : Boolean := False;
   Cont_Ptr, Cont_Pos : Natural := 0;
   --  Accumulateur : type (%, !, #, $), valeur numérique et chaîne
   VT : Character := '!';
   VN : Long_Float := 0.0;
   VS : US;
   Def_T    : array (Character range 'A' .. 'Z') of Character := (others => '!');
   Opt_Base, Fn_Depth, Ev_Depth : Natural := 0;

   type For_Rec is record
      R        : Ref;
      Lim, Stp : Long_Float;
      LP, Pos  : Natural;
   end record;
   type Gosub_Rec is record
      LP, Pos, For_SP, While_SP : Natural;
      Jmp : Boolean;
      Ev  : Natural;
   end record;
   type While_Rec is record
      LP, Pos : Natural;
   end record;
   For_Stk   : array (1 .. Max_For) of For_Rec;
   Gosub_Stk : array (1 .. Max_Gosub) of Gosub_Rec;
   While_Stk : array (1 .. Max_While) of While_Rec;
   For_SP, Gosub_SP, While_SP : Natural := 0;

   Data_Ptr  : Positive := 1;
   Data_Pos  : Natural := 0;
   Data_Line : Integer := 0;
   Data_In   : Boolean := False;
   Rnd_X     : Unsigned_64 := 16#4FC752#;
   Out_F     : Integer := 0;
   LP_Col    : Natural := 0;

   type File_Rec is record
      H    : System.Address := Null_Address;
      Mode : Character := ' ';
      Col  : Natural := 0;
      Cnt  : Natural := 0;
      Look : Integer := -1;
      Len  : Natural := 128;
      Buf  : US;
      Rec  : Natural := 0;
      Eof  : Boolean := False;
   end record;
   Files : array (1 .. Max_File) of File_Rec;

   type Field_Rec is record
      F, Ofs, Len : Natural;
      R           : Ref;
   end record;
   package Field_Vectors is new Ada.Containers.Vectors (Natural, Field_Rec);
   Fields : Field_Vectors.Vector;

   type Fn_Rec is record
      LP, Pos : Natural;
   end record;
   package Fn_Vectors is new Ada.Containers.Vectors (Natural, Fn_Rec);
   Fn_List  : Fn_Vectors.Vector;
   Fn_Names : Name_Maps.Map;

   Key_Buf   : US;
   File_Name : US;
   Key_List  : array (1 .. 10) of US;
   Auto_Line, Auto_Step : Integer := 10;
   Is_Auto, Is_Edit : Boolean := False;
   Show_Ok   : Boolean := True;
   Def_Seg   : Integer := 0;
   Mem       : array (0 .. 65535) of Unsigned_8 := (others => 0);
   Poll_Cnt  : Unsigned_32 := 0;
   P_Oct : Integer := 4;
   P_Len : Integer := 4;
   P_Tempo : Integer := 120;
   Draw_Scale : Integer := 4;

   subtype Ev_Index is Integer range 1 .. 29;
   Ev_Line : array (Ev_Index) of Integer := (others => 0);
   Ev_St   : array (Ev_Index) of Natural := (others => 0);
   Ev_Pend : array (Ev_Index) of Boolean := (others => False);
   Timer_Int : Long_Float := 1.0;
   Timer_Ref : Long_Float := 0.0;
   Common_Str : US := +",";
   Env_Map    : Str_Maps.Map;

   package Ref_Maps is new Ada.Containers.Indefinite_Ordered_Maps (String, Ref);
   Var_Ptrs : Ref_Maps.Map;
   Ptr_Keys : Name_Maps.Map;

   --  Écran texte
   Scr_W        : Integer := 80;
   V_Top        : Integer := 1;
   V_Bot        : Integer := 24;
   Scr_Row      : Integer := 1;
   Scr_Col      : Integer := 0;
   Raw          : Boolean := False;
   Stty_Saved   : Boolean := False;
   Eof_Count    : Natural := 0;

   --  Écran graphique
   In_Graph : Boolean := False;
   G_Mode   : Integer := 0;
   GW_W     : Integer := 640;
   GW_H     : Integer := 200;
   GLX, GLY : Integer := 0;
   G_Col, G_Row : Integer := 0;
   G_Fore   : Integer := 15;
   G_Back   : Integer := 0;
   type Pixel_Array is array (0 .. 640 * 350 - 1) of Unsigned_8;
   type Pixel_Access is access Pixel_Array;
   Pix : constant Pixel_Access := new Pixel_Array'(others => 0);
   type G_Char is record
      Ch    : Character := NUL;
      Color : Integer := 15;
   end record;
   G_Text   : array (0 .. 24, 0 .. 79) of G_Char;
   Palette  : array (0 .. 15) of Integer;
   G_Dirty  : Boolean := False;
   G_Last   : Ada.Calendar.Time := Ada.Calendar.Clock;
   View_On, Win_On, Win_Scr : Boolean := False;
   VX1, VY1, VX2, VY2, VOX, VOY : Integer := 0;
   WX1, WY1 : Long_Float := 0.0;
   WX2, WY2 : Long_Float := 1.0;

   ----------------------------------------------------------------------------
   --  Analyse du texte de la ligne courante
   ----------------------------------------------------------------------------

   function Line_Ch (P : Natural) return Character is
     (if P < CL_Len then CL (P + 1) else NUL);

   function Cur return Character is (Line_Ch (C_Pos));

   procedure Set_Line (S : String) is
   begin
      CL_Len := Integer'Min (S'Length, CL'Length);
      CL (1 .. CL_Len) := S (S'First .. S'First + CL_Len - 1);
   end Set_Line;

   procedure Skip_Sp is
   begin
      while C_Pos < CL_Len
        and then (CL (C_Pos + 1) = ' ' or else CL (C_Pos + 1) = TAB_Ch)
      loop
         C_Pos := C_Pos + 1;
      end loop;
   end Skip_Sp;

   function Next_Ch return Character is
   begin
      Skip_Sp;
      return Cur;
   end Next_Ch;

   function Tok_In (S : String; P : Natural) return Integer is
      C : constant Character := At0 (S, P);
   begin
      if C = FF_Tok then
         return Character'Pos (At0 (S, P + 1));
      elsif Character'Pos (C) >= 16#81# then
         return Character'Pos (C) - 16#80#;
      else
         return 0;
      end if;
   end Tok_In;

   function Tok_At (P : Natural) return Integer is
   begin
      return Tok_In (CL (1 .. CL_Len), P);
   end Tok_At;

   function Peek_Tok return Integer is
   begin
      Skip_Sp;
      return Tok_At (C_Pos);
   end Peek_Tok;

   procedure Skip_Tok is
   begin
      C_Pos := C_Pos + (if Cur = FF_Tok then 2 else 1);
   end Skip_Tok;

   function Accept_Tok (T : Integer) return Boolean is
   begin
      if Peek_Tok /= T then
         return False;
      end if;
      Skip_Tok;
      return True;
   end Accept_Tok;

   procedure Expect_Tok (T : Integer) is
   begin
      if not Accept_Tok (T) then
         Syn_Err;
      end if;
   end Expect_Tok;

   function Accept_Ch (C : Character) return Boolean is
   begin
      if Next_Ch /= C then
         return False;
      end if;
      C_Pos := C_Pos + 1;
      return True;
   end Accept_Ch;

   procedure Expect (C : Character) is
   begin
      if not Accept_Ch (C) then
         Syn_Err;
      end if;
   end Expect;

   function Next_Is_Digit return Boolean is (Is_Digit (Next_Ch));

   function End_Of_Stmt return Boolean is
      C : constant Character := Next_Ch;
   begin
      return C = NUL or else C = ':' or else C = ''' or else Tok_At (C_Pos) = kELSE;
   end End_Of_Stmt;

   function Tok_Str (K : Integer) return String is
   begin
      if K <= 126 then
         return (1 => Character'Val (16#80# + K));
      else
         return FF_Tok & Character'Val (K);
      end if;
   end Tok_Str;

   procedure Skip_String is
   begin
      loop
         C_Pos := C_Pos + 1;
         exit when C_Pos >= CL_Len or else Cur = '"';
      end loop;
      C_Pos := C_Pos + 1;
   end Skip_String;

   --  Avance jusqu'à la fin d'un DATA (':' hors guillemets)
   procedure Skip_Data is
      Q : Boolean := False;
   begin
      while C_Pos < CL_Len loop
         if Cur = '"' then
            Q := not Q;
         elsif Cur = ':' and not Q then
            return;
         end if;
         C_Pos := C_Pos + 1;
      end loop;
   end Skip_Data;

   --  Avance jusqu'à la fin de l'instruction courante
   procedure Skip_Stmt is
   begin
      while C_Pos < CL_Len loop
         if Cur = '"' then
            Skip_String;
         elsif Cur = ':' or else Cur = ''' or else Tok_At (C_Pos) = kELSE then
            return;
         else
            Skip_Tok;
         end if;
      end loop;
   end Skip_Stmt;

   --  Lecture d'un nom de variable, avec son suffixe de type
   function Read_Name return String is
      K : String (1 .. 41);
      N : Natural := 0;
      T : Character;
   begin
      Skip_Sp;
      while Is_Name (Cur) loop
         if N < 40 then
            N := N + 1;
            K (N) := Cur;
         end if;
         C_Pos := C_Pos + 1;
      end loop;
      T := Cur;
      if Is_Type (T) then
         C_Pos := C_Pos + 1;
      else
         T := (if N > 0 and then Is_Alpha (K (1)) then Def_T (K (1)) else '!');
      end if;
      K (N + 1) := T;
      return K (1 .. N + 1);
   end Read_Name;

   function Parse_Line_Num return Integer is
      L : Integer := 0;
   begin
      if not Next_Is_Digit then
         Syn_Err;
      end if;
      while Is_Digit (Cur) loop
         if L < 100_000 then
            L := L * 10 + Character'Pos (Cur) - 48;
         end if;
         C_Pos := C_Pos + 1;
      end loop;
      if L > 65529 then
         Syn_Err;
      end if;
      return L;
   end Parse_Line_Num;

   function Read_Word return String is
      K : US;
   begin
      Skip_Sp;
      while Is_Alpha (Cur) loop
         Append (K, Cur);
         C_Pos := C_Pos + 1;
      end loop;
      return -K;
   end Read_Word;

   ----------------------------------------------------------------------------
   --  Liste des lignes du programme
   ----------------------------------------------------------------------------

   --  Found indique si la ligne existe ; I est sa position ou celle d'insertion
   procedure Find_Line (N : Integer; Found : out Boolean; I : out Positive) is
      L : Integer := 1;
      H : Integer := Line_Count;
      M : Integer;
   begin
      Found := False;
      while L <= H loop
         M := (L + H) / 2;
         if Num_Of (M) = N then
            Found := True;
            I := M;
            return;
         elsif Num_Of (M) < N then
            L := M + 1;
         else
            H := M - 1;
         end if;
      end loop;
      I := L;
   end Find_Line;

   function Line_Exists (N : Integer) return Boolean is
      F : Boolean;
      I : Positive;
   begin
      Find_Line (N, F, I);
      return F;
   end Line_Exists;

   procedure Store_Line (N : Integer; Text : String) is
      Found : Boolean;
      I     : Positive;
   begin
      Find_Line (N, Found, I);
      if Found then
         Prog.Delete (I);
      end if;
      if Text = "" then
         return;
      end if;
      if Line_Count >= Max_Line then
         Err (7);
      end if;
      if I > Line_Count then
         Prog.Append (Line_Rec'(N, +Text));
      else
         Prog.Insert (I, Line_Rec'(N, +Text));
      end if;
   end Store_Line;

   procedure Load_Line (P : Natural) is
   begin
      if P = 0 then
         Set_Line (-Direct_Line);
      elsif P <= Line_Count then
         Set_Line (Text_Of (P));
      else
         CL_Len := 0;
      end if;
      Cur_Ptr := P;
   end Load_Line;

   ----------------------------------------------------------------------------
   --  Conversion en jetons (comme le « cruncher » du GW-BASIC) et inverse
   ----------------------------------------------------------------------------

   --  Jeton et longueur du mot réservé à la position I (0 si aucun)
   procedure Match_KW (S : String; I : Natural; K, L : out Natural) is
      Len : constant Natural := S'Length;
      function U (P : Natural) return Character is (Up (At0 (S, P)));
      J : Natural;
   begin
      K := 0;
      L := 0;
      if I + 4 < Len and then U (I) = 'G' and then U (I + 1) = 'O'
        and then At0 (S, I + 2) = ' '
      then
         J := I + 2;
         while J + 1 < Len and then At0 (S, J) = ' ' loop
            J := J + 1;
         end loop;
         if U (J) = 'T' and U (J + 1) = 'O' then
            K := kGOTO;
            L := J + 2 - I;
            return;
         elsif U (J) = 'S' and U (J + 1) = 'U' and U (J + 2) = 'B' then
            K := kGOSUB;
            L := J + 3 - I;
            return;
         end if;
      end if;
      for T in KW'Range loop
         declare
            N : constant Natural := Length (KW (T));
         begin
            if N > 0 and then I + N <= Len
              and then Element (KW (T), 1) = U (I)
              and then Upper (Sub (S, I, N)) = -KW (T)
              and then (Element (KW (T), N) = '(' or else T = kFN or else T = kUSR
                        or else I + N >= Len or else not Is_Name (U (I + N)))
            then
               K := T;
               L := N;
               return;
            end if;
         end;
      end loop;
   end Match_KW;

   function Crunch (S : String) return String is
      R      : US;
      I      : Natural := 0;
      Len    : constant Natural := S'Length;
      In_Q   : Boolean := False;
      Lit    : Boolean := False;
      Data_M : Boolean := False;
      C, E   : Character;
      K, L   : Natural;

      procedure Copy_Ch is
      begin
         Append (R, Up (At0 (S, I)));
         I := I + 1;
      end Copy_Ch;
   begin
      while I < Len loop
         C := At0 (S, I);
         if Lit then
            Append (R, C);
         elsif C = '"' then
            In_Q := not In_Q;
            Append (R, C);
         elsif In_Q then
            Append (R, C);
         elsif Data_M then
            Append (R, C);
            if C = ':' then
               Data_M := False;
            end if;
         elsif C = ''' then
            Lit := True;
            Append (R, C);
         elsif C = '?' then
            Append (R, Tok_Str (kPRINT));
         elsif Is_Alpha (Up (C)) then
            Match_KW (S, I, K, L);
            if K > 0 then
               Append (R, Tok_Str (K));
               I := I + L;
               if K = kREM then
                  Lit := True;
               elsif K = kDATA then
                  Data_M := True;
               end if;
            else
               while I < Len and then Is_Name (Up (At0 (S, I))) loop
                  Copy_Ch;
               end loop;
            end if;
            goto Continue;
         elsif Is_Digit (C) or C = '.' then
            while I < Len and then (Is_Digit (At0 (S, I)) or At0 (S, I) = '.') loop
               Copy_Ch;
            end loop;
            E := Up (At0 (S, I));
            if I + 1 < Len and then (E = 'E' or E = 'D')
              and then (Is_Digit (At0 (S, I + 1)) or At0 (S, I + 1) = '+'
                        or At0 (S, I + 1) = '-')
            then
               Copy_Ch;
               Copy_Ch;
               while I < Len and then Is_Digit (At0 (S, I)) loop
                  Copy_Ch;
               end loop;
            end if;
            goto Continue;
         elsif C = '&' then
            Copy_Ch;
            while I < Len and then
              (Is_Digit (At0 (S, I)) or Up (At0 (S, I)) in 'A' .. 'F'
               or Up (At0 (S, I)) = 'H' or Up (At0 (S, I)) = 'O')
            loop
               Copy_Ch;
            end loop;
            goto Continue;
         elsif Character'Pos (C) < 128 then
            Append (R, C);
         end if;
         I := I + 1;
         <<Continue>>
      end loop;
      return Sub (-R, 0, 255);
   end Crunch;

   --  Conversion inverse, pour LIST et SAVE
   function Detok (S : String) return String is
      R      : US;
      I      : Natural := 0;
      In_Q   : Boolean := False;
      Lit    : Boolean := False;
      Data_M : Boolean := False;
      C      : Character;
      T      : Integer;
   begin
      while I < S'Length loop
         C := At0 (S, I);
         if Lit then
            Append (R, C);
         elsif C = '"' then
            In_Q := not In_Q;
            Append (R, C);
         elsif In_Q then
            Append (R, C);
         elsif Data_M then
            Append (R, C);
            if C = ':' then
               Data_M := False;
            end if;
         elsif C = ''' then
            Lit := True;
            Append (R, C);
         elsif Character'Pos (C) >= 16#81# then
            T := Tok_In (S, I);
            if C = FF_Tok then
               I := I + 1;
            end if;
            if T in KW'Range then
               Append (R, KW (T));
            end if;
            if T = kREM then
               Lit := True;
            elsif T = kDATA then
               Data_M := True;
            end if;
         else
            Append (R, C);
         end if;
         I := I + 1;
      end loop;
      return -R;
   end Detok;

   ----------------------------------------------------------------------------
   --  Écran
   ----------------------------------------------------------------------------

   --  Vrai si la chaîne est du UTF-8 bien formé
   function Valid_UTF8 (S : String) return Boolean is
      I : Integer := S'First;
      C : Natural;
      N : Natural;
   begin
      while I <= S'Last loop
         C := Character'Pos (S (I));
         if C < 128 then
            N := 0;
         elsif C in 16#C2# .. 16#DF# then
            N := 1;
         elsif C in 16#E0# .. 16#EF# then
            N := 2;
         elsif C in 16#F0# .. 16#F4# then
            N := 3;
         else
            return False;
         end if;
         if I + N > S'Last then
            return False;
         end if;
         for J in I + 1 .. I + N loop
            if Character'Pos (S (J)) not in 16#80# .. 16#BF# then
               return False;
            end if;
         end loop;
         I := I + N + 1;
      end loop;
      return True;
   end Valid_UTF8;

   --  Caractères 128 à 255 de la page de code 437
   CP437 : constant String :=
     "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐"
     & "└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■ ";

   function CP437_Char (Code : Natural) return String is
      K     : Integer := 127;
      I     : Integer := CP437'First;
      First : Integer;
   begin
      while I <= CP437'Last loop
         First := I;
         I := I + 1;
         while I <= CP437'Last
           and then Character'Pos (CP437 (I)) in 16#80# .. 16#BF#
         loop
            I := I + 1;
         end loop;
         K := K + 1;
         if K = Code then
            return CP437 (First .. I - 1);
         end if;
      end loop;
      return "?";
   end CP437_Char;

   --  Convertit les octets de la page de code 437 (programmes DOS) en UTF-8
   function To_UTF8 (S : String) return String is
      R : US;
   begin
      if Valid_UTF8 (S) then
         return S;
      end if;
      for C of S loop
         if Character'Pos (C) < 128 then
            Append (R, C);
         else
            Append (R, CP437_Char (Character'Pos (C)));
         end if;
      end loop;
      return -R;
   end To_UTF8;

   procedure Ansi (Code : String) is
   begin
      if TTY_Out then
         Put_Out (ASCII.ESC & "[" & Code);
      end if;
   end Ansi;

   --  Écrit du texte sur l'écran en suivant la position du curseur
   procedure Scr_Write (S : String) is
      UTF : constant Boolean := Valid_UTF8 (S);
      N   : Natural := 0;
   begin
      if S = "" then
         return;
      end if;
      Put_Out (To_UTF8 (S));
      for C of S loop
         if Character'Pos (C) >= 32
           and then not (UTF and then Character'Pos (C) in 16#80# .. 16#BF#)
         then
            N := N + 1;
         end if;
      end loop;
      Scr_Col := Scr_Col + N;
      while Scr_Col > Scr_W loop
         Scr_Col := Scr_Col - Scr_W;
         Scr_Row := Integer'Min (Scr_Row + 1, V_Bot);
      end loop;
   end Scr_Write;

   procedure New_Line_Scr is
   begin
      Put_Out ((1 => LF_Ch));
      Scr_Col := 0;
      Scr_Row := Integer'Min (Scr_Row + 1, V_Bot);
   end New_Line_Scr;

   procedure G_New_Line is
   begin
      G_Col := 0;
      if G_Row < 23 then
         G_Row := G_Row + 1;
      end if;
   end G_New_Line;

   procedure G_Out (S : String) is
   begin
      for C of S loop
         if C = CR_Ch then
            G_New_Line;
         elsif C >= ' ' then
            if G_Col >= Scr_W then
               G_New_Line;
            end if;
            G_Text (G_Row, G_Col) := (C, G_Fore);
            G_Col := G_Col + 1;
         end if;
      end loop;
      G_Dirty := True;
   end G_Out;

   --  En mode graphique sur un terminal, le texte fait partie de l'image
   function Graph_Text return Boolean is (In_Graph and TTY_Out);

   procedure Append_To_Printer (S : String) is
      H  : constant System.Address := C_Fopen (To_C ("LPT1.TXT"), To_C ("ab"));
      OK : Boolean;
      R  : int;
      pragma Unreferenced (R);
   begin
      if H /= Null_Address then
         F_Write (H, S, OK);
         R := C_Fclose (H);
      end if;
   end Append_To_Printer;

   procedure Out_S (S : String) is
      OK : Boolean;
   begin
      if Out_F = 0 then
         if Graph_Text then
            G_Out (S);
         else
            Scr_Write (S);
         end if;
      elsif Out_F = -1 then
         Append_To_Printer (S);
         LP_Col := LP_Col + S'Length;
      else
         F_Write (Files (Out_F).H, S, OK);
         if not OK then
            Err (57);
         end if;
         Files (Out_F).Col := Files (Out_F).Col + S'Length;
         Files (Out_F).Cnt := Files (Out_F).Cnt + S'Length;
      end if;
   end Out_S;

   procedure Out_Ln is
      OK : Boolean;
   begin
      if Out_F = 0 then
         if Graph_Text then
            G_New_Line;
         else
            New_Line_Scr;
         end if;
      elsif Out_F = -1 then
         Append_To_Printer ((1 => LF_Ch));
         LP_Col := 0;
      else
         F_Write (Files (Out_F).H, (1 => LF_Ch), OK);
         if not OK then
            Err (57);
         end if;
         Files (Out_F).Col := 0;
      end if;
   end Out_Ln;

   function Out_Col return Integer is
   begin
      if Out_F = 0 then
         return (if Graph_Text then G_Col else Scr_Col);
      elsif Out_F = -1 then
         return LP_Col;
      else
         return Files (Out_F).Col;
      end if;
   end Out_Col;

   function Out_Width return Integer is
     (if Out_F = 0 then Scr_W elsif Out_F = -1 then 80 else 255);

   procedure Screen_Msg (S : String) is
   begin
      Out_F := 0;
      if Out_Col > 0 then
         Out_Ln;
      end if;
      Out_S (S);
      Out_Ln;
   end Screen_Msg;

   --  Division par zéro et dépassement : un message, puis l'exécution continue
   procedure Soft_Err (N : Integer) is
      F : constant Integer := Out_F;
   begin
      if On_Err_Line /= 0 and not In_Handler then
         Err (N);
      end if;
      Screen_Msg (Err_Text (N));
      Out_F := F;
   end Soft_Err;

   function Without_CR (S : String) return String is
      R : US;
   begin
      for C of S loop
         if C /= CR_Ch then
            Append (R, C);
         end if;
      end loop;
      return -R;
   end Without_CR;

   procedure Show_Function_Key is
      N : constant Integer := Scr_W / 8;
   begin
      if In_Graph or not TTY_Out then
         return;
      end if;
      Put_Out (ASCII.ESC & "7" & ASCII.ESC & "[25;1H" & ASCII.ESC & "[2K");
      if Key_Function then
         for I in 1 .. N loop
            declare
               Temp : constant String := Sub (Without_CR (-Key_List (I)), 0, 6);
            begin
               Ansi ("0m");
               Put_Out (Img (Long_Long_Integer (I mod 10)));
               Ansi ("7m");
               Put_Out (Temp);
               Ansi ("0m");
               if I < N then
                  Put_Out (Rep (' ', 7 - Temp'Length));
               end if;
            end;
         end loop;
      end if;
      Put_Out (ASCII.ESC & "8");
   end Show_Function_Key;

   procedure Clear_Screen is
   begin
      Ansi ("2J");
      Ansi (Img (Long_Long_Integer (V_Top)) & ";1H");
      if not TTY_Out and Scr_Col > 0 then
         Put_Out ((1 => LF_Ch));
      end if;
      Scr_Row := V_Top;
      Scr_Col := 0;
   end Clear_Screen;

   ----------------------------------------------------------------------------
   --  Image du mode graphique
   ----------------------------------------------------------------------------

   procedure View_Rect (X1, Y1, X2, Y2 : out Integer) is
   begin
      if View_On then
         X1 := VX1; Y1 := VY1; X2 := VX2; Y2 := VY2;
      else
         X1 := 0; Y1 := 0; X2 := GW_W - 1; Y2 := GW_H - 1;
      end if;
   end View_Rect;

   --  Les coordonnées des fonctions suivantes sont relatives à la fenêtre VIEW
   procedure Put_Pixel (X, Y, C : Integer) is
      X1, Y1, X2, Y2, PX, PY : Integer;
   begin
      View_Rect (X1, Y1, X2, Y2);
      PX := X + X1;
      PY := Y + Y1;
      if PX < X1 or PY < Y1 or PX > X2 or PY > Y2 then
         return;
      end if;
      Pix (PY * GW_W + PX) := Unsigned_8 (C mod 256);
      G_Dirty := True;
   end Put_Pixel;

   function Get_Pixel (X, Y : Integer) return Integer is
      X1, Y1, X2, Y2, PX, PY : Integer;
   begin
      View_Rect (X1, Y1, X2, Y2);
      PX := X + X1;
      PY := Y + Y1;
      if PX < 0 or PY < 0 or PX >= GW_W or PY >= GW_H then
         return 0;
      end if;
      return Integer (Pix (PY * GW_W + PX));
   end Get_Pixel;

   procedure Bar (X1, Y1, X2, Y2, C : Integer) is
   begin
      for Y in Integer'Max (Y1, -GW_H) .. Integer'Min (Y2, 2 * GW_H) loop
         for X in Integer'Max (X1, -GW_W) .. Integer'Min (X2, 2 * GW_W) loop
            Put_Pixel (X, Y, C);
         end loop;
      end loop;
   end Bar;

   procedure Draw_Line (X1, Y1, X2, Y2, C : Integer) is
      X  : Integer := X1;
      Y  : Integer := Y1;
      DX : constant Integer := abs (X2 - X1);
      DY : constant Integer := -abs (Y2 - Y1);
      SX : constant Integer := (if X1 < X2 then 1 else -1);
      SY : constant Integer := (if Y1 < Y2 then 1 else -1);
      E  : Integer := DX + DY;
      E2 : Integer;
   begin
      for Guard in 1 .. 200_000 loop
         Put_Pixel (X, Y, C);
         exit when X = X2 and Y = Y2;
         E2 := 2 * E;
         if E2 >= DY then
            E := E + DY;
            X := X + SX;
         end if;
         if E2 <= DX then
            E := E + DX;
            Y := Y + SY;
         end if;
      end loop;
   end Draw_Line;

   procedure Rectangle (X1, Y1, X2, Y2, C : Integer) is
   begin
      Draw_Line (X1, Y1, X2, Y1, C);
      Draw_Line (X2, Y1, X2, Y2, C);
      Draw_Line (X2, Y2, X1, Y2, C);
      Draw_Line (X1, Y2, X1, Y1, C);
   end Rectangle;

   procedure Ellipse (X, Y, A1, A2, RX, RY, C : Integer) is
      Last   : constant Integer := (if A2 < A1 then A2 + 360 else A2);
      Steps  : constant Integer :=
        Integer'Max (8, Integer'Min (4000, (RX + RY) * (Last - A1) / 45));
      PX, PY : Integer := 0;
      NX, NY : Integer;
      T      : Long_Float;
   begin
      for I in 0 .. Steps loop
         T := (Long_Float (A1) + Long_Float (Last - A1) * Long_Float (I)
               / Long_Float (Steps)) * Ada.Numerics.Pi / 180.0;
         NX := Integer (Round_I (Long_Float (X) + Long_Float (RX) * Math.Cos (T)));
         NY := Integer (Round_I (Long_Float (Y) - Long_Float (RY) * Math.Sin (T)));
         if I = 0 then
            Put_Pixel (NX, NY, C);
         else
            Draw_Line (PX, PY, NX, NY, C);
         end if;
         PX := NX;
         PY := NY;
      end loop;
   end Ellipse;

   --  Couleur RVB d'une des 64 couleurs EGA
   function EGA_Color (V : Integer) return String is
      function Bit (N : Natural) return Integer is ((V / 2 ** N) mod 2);
   begin
      return Img (Long_Long_Integer (Bit (2) * 170 + Bit (5) * 85)) & ";"
        & Img (Long_Long_Integer (Bit (1) * 170 + Bit (4) * 85)) & ";"
        & Img (Long_Long_Integer (Bit (0) * 170 + Bit (3) * 85));
   end EGA_Color;

   procedure Reset_Palette is
   begin
      Palette := (0, 1, 2, 3, 4, 5, 20, 7, 56, 57, 58, 59, 60, 61, 62, 63);
   end Reset_Palette;

   --  Affiche l'écran graphique dans le terminal : 80 colonnes sur 25 lignes,
   --  deux points par caractère (demi-blocs, couleurs 24 bits).
   procedure Render_Graph is
      type Sub_Image is array (0 .. 49, 0 .. 79) of Integer;
      Best   : Sub_Image := (others => (others => -1));
      Output : US;
      Text_W : constant Integer := Integer'Max (1, 80 / Scr_W);

      --  La couleur la plus fréquente du bloc, pour conserver les traits fins
      procedure Sample is
         BW : constant Integer := GW_W / 80;
         Count : array (0 .. 15) of Natural;
         Max   : Natural;
         Y0, Y1 : Integer;
         C     : Integer;
      begin
         for SY in 0 .. 49 loop
            Y0 := (SY * GW_H + 49) / 50;
            Y1 := ((SY + 1) * GW_H + 49) / 50 - 1;
            for SX in 0 .. 79 loop
               Count := (others => 0);
               Max := 0;
               for Y in Y0 .. Y1 loop
                  for X in SX * BW .. SX * BW + BW - 1 loop
                     C := Integer (Pix (Y * GW_W + X)) mod 16;
                     if C /= 0 then
                        Count (C) := Count (C) + 1;
                        if Count (C) > Max then
                           Max := Count (C);
                           Best (SY, SX) := C;
                        end if;
                     end if;
                  end loop;
               end loop;
            end loop;
         end loop;
      end Sample;

      function Color (X, Y : Integer) return String is
        (EGA_Color (Palette (if Best (Y, X) < 0 then G_Back mod 16 else Best (Y, X))));
      Cell_X : Integer;
   begin
      if not (In_Graph and TTY_Out and G_Dirty) then
         return;
      end if;
      G_Dirty := False;
      G_Last := Ada.Calendar.Clock;
      Sample;
      --  Chaque rangée est positionnée : aucun saut de ligne, aucun défilement
      for Row in 0 .. 24 loop
         Append (Output, ASCII.ESC & "[" & Img (Long_Long_Integer (Row + 1)) & ";1H");
         for X in 0 .. 79 loop
            Cell_X := X / Text_W;
            if Cell_X < 80 and then G_Text (Row, Cell_X).Ch /= NUL then
               if X mod Text_W = 0 then
                  Append (Output, ASCII.ESC & "[48;2;"
                          & EGA_Color (Palette (G_Back mod 16)) & ";38;2;"
                          & EGA_Color (Palette (G_Text (Row, Cell_X).Color mod 16))
                          & "m" & To_UTF8 ((1 => G_Text (Row, Cell_X).Ch))
                          & Rep (' ', Text_W - 1));
               end if;
            else
               Append (Output, ASCII.ESC & "[38;2;" & Color (X, 2 * Row) & ";48;2;"
                       & Color (X, 2 * Row + 1) & "m▀");
            end if;
         end loop;
         Append (Output, ASCII.ESC & "[0m");
      end loop;
      --  Le curseur est placé là où le texte suivant sera écrit
      Put_Out (-Output);
      Put_Out (ASCII.ESC & "[" & Img (Long_Long_Integer (G_Row + 1)) & ";"
               & Img (Long_Long_Integer (G_Col * Text_W + 1)) & "H");
      Flush_Out;
   end Render_Graph;

   ----------------------------------------------------------------------------
   --  Clavier
   ----------------------------------------------------------------------------

   In_Buf : US;       --  Octets déjà lus sur l'entrée standard
   In_Pos : Natural := 0;

   function Input_Ready (Ms : Integer) return Boolean is
      P : aliased Poll_Fd := (Fd => 0, Events => 1, Revents => 0);
   begin
      return In_Pos < Length (In_Buf) or else C_Poll (P'Access, 1, int (Ms)) > 0;
   end Input_Ready;

   --  Lit les octets disponibles (bloquant s'il n'y en a aucun)
   function Fill_Input return Boolean is
      Buf : String (1 .. 4096);
      N   : long;
   begin
      if In_Pos < Length (In_Buf) then
         return True;
      end if;
      N := C_Read (0, Buf'Address, Buf'Length);
      if N <= 0 then
         return False;
      end if;
      In_Buf := +Buf (1 .. Integer (N));
      In_Pos := 0;
      return True;
   end Fill_Input;

   function Read_Byte (C : out Character) return Boolean is
   begin
      C := NUL;
      if not Fill_Input then
         return False;
      end if;
      In_Pos := In_Pos + 1;
      C := Element (In_Buf, In_Pos);
      return True;
   end Read_Byte;

   function Take_Input return String is
   begin
      if not Fill_Input then
         return "";
      end if;
      return S : constant String := Slice (In_Buf, In_Pos + 1, Length (In_Buf)) do
         In_Pos := Length (In_Buf);
      end return;
   end Take_Input;

   --  Lecture touche par touche, au moyen de la commande « stty »
   procedure Raw_Mode (On : Boolean) is
      R : int;
      pragma Unreferenced (R);
   begin
      if not TTY_In or (On = Raw) then
         return;
      end if;
      Flush_Out;
      if On then
         Stty_Saved := True;
         R := C_System (To_C ("stty -icanon -echo min 1 2>/dev/null"));
      elsif Stty_Saved then
         R := C_System (To_C ("stty icanon echo 2>/dev/null"));
      end if;
      Raw := On;
   end Raw_Mode;

   --  Convertit les séquences d'un terminal en touches étendues du PC
   function Map_Keys (S : String) return String is
      R : US;
      I : Integer := S'First;

      function Try (Seq : String; Code : Character) return Boolean is
      begin
         if I + Seq'Length <= S'Last
           and then S (I + 1 .. I + Seq'Length) = Seq
         then
            Append (R, NUL);
            Append (R, Code);
            I := I + Seq'Length + 1;
            return True;
         end if;
         return False;
      end Try;
   begin
      while I <= S'Last loop
         if S (I) = ASCII.ESC
           and then (Try ("[A", 'H') or else Try ("[B", 'P') or else Try ("[C", 'M')
                     or else Try ("[D", 'K') or else Try ("[H", 'G')
                     or else Try ("[F", 'O') or else Try ("[2~", 'R')
                     or else Try ("[3~", 'S') or else Try ("OP", ';')
                     or else Try ("OQ", '<') or else Try ("OR", '=')
                     or else Try ("OS", '>') or else Try ("[15~", '?')
                     or else Try ("[17~", '@') or else Try ("[18~", 'A')
                     or else Try ("[19~", 'B') or else Try ("[20~", 'C')
                     or else Try ("[21~", 'D'))
         then
            null;
         else
            Append (R, (if S (I) = LF_Ch then CR_Ch
                        elsif S (I) = ASCII.DEL then ASCII.BS
                        else S (I)));
            I := I + 1;
         end if;
      end loop;
      return -R;
   end Map_Keys;

   procedure Poll_Key is
   begin
      if not Raw or else not Input_Ready (0) then
         return;
      end if;
      declare
         S : constant String := Map_Keys (Take_Input);
         I : Integer := S'First;
         C, E : Character;
         K : Integer;
      begin
         while I <= S'Last loop
            C := S (I);
            K := 0;
            E := NUL;
            if C = NUL and I < S'Last then
               I := I + 1;
               E := S (I);
               case Character'Pos (E) is
                  when 59 .. 68 => K := Character'Pos (E) - 58;
                  when 72 => K := 11;
                  when 75 => K := 12;
                  when 77 => K := 13;
                  when 80 => K := 14;
                  when others => null;
               end case;
            end if;
            if K > 0 and then Ev_St (K) /= 0 then
               Ev_Pend (K) := True;
            elsif C = ASCII.ETX then
               Break_Flag := True;
            elsif Length (Key_Buf) < 18 then
               Append (Key_Buf, C);
               if C = NUL and E /= NUL then
                  Append (Key_Buf, E);
               end if;
            end if;
            I := I + 1;
         end loop;
      end;
   end Poll_Key;

   function Take_Key (N : Natural) return String is
      K : constant String := Slice (Key_Buf, 1, Integer'Min (N, Length (Key_Buf)));
   begin
      Delete (Key_Buf, 1, K'Length);
      return K;
   end Take_Key;

   --  INKEY$
   function In_Key return String is
      use type Ada.Calendar.Time;
      C : Character;
   begin
      Flush_Out;
      if TTY_In then
         Raw_Mode (True);
         Poll_Key;
         if In_Graph and then Ada.Calendar.Clock - G_Last > 0.1 then
            Render_Graph;
         end if;
         if Length (Key_Buf) = 0 then
            delay 0.001;
         end if;
      elsif Length (Key_Buf) = 0 then
         if Read_Byte (C) then
            Key_Buf := +(1 => (if C = LF_Ch then CR_Ch else C));
         else
            --  Évite une boucle sans fin quand l'entrée redirigée est épuisée
            Eof_Count := Eof_Count + 1;
            if Eof_Count > 10_000 then
               raise GW_Exit;
            end if;
         end if;
      end if;
      if Length (Key_Buf) = 0 then
         return "";
      end if;
      return Take_Key (if Element (Key_Buf, 1) = NUL then 2 else 1);
   end In_Key;

   function Get_Key return String is
      C : Character;
   begin
      Render_Graph;
      Flush_Out;
      while Length (Key_Buf) = 0 loop
         if TTY_In then
            Raw_Mode (True);
            if Input_Ready (100) then
               Poll_Key;
            end if;
         elsif Read_Byte (C) then
            Key_Buf := +(1 => (if C = LF_Ch then CR_Ch else C));
         else
            raise GW_Exit;
         end if;
         if Break_Requested then
            return (1 => ASCII.ETX);
         end if;
      end loop;
      return Take_Key (1);
   end Get_Key;

   --  Lit une ligne au clavier. Cancelled est vrai après Ctrl+C.
   function Edit_Line (Cancelled : out Boolean) return String is
      R     : US;
      C     : Character;
      Got   : Boolean := False;
   begin
      Cancelled := False;
      Render_Graph;
      Raw_Mode (False);
      Key_Buf := Null_Unbounded_String;
      Flush_Out;
      if TTY_In then
         while not Break_Requested and then not Input_Ready (200) loop
            null;
         end loop;
      end if;
      if Break_Requested then
         Break_Flag := False;
         Cancelled := True;
         return "";
      end if;
      loop
         exit when not Read_Byte (C);
         Got := True;
         exit when C = LF_Ch;
         if Length (R) < 1024 then
            Append (R, C);
         end if;
      end loop;
      if Break_Requested then
         Break_Flag := False;
         Cancelled := True;
         return "";
      end if;
      if not Got then
         raise GW_Exit;
      end if;
      if Length (R) > 0 and then Element (R, Length (R)) = CR_Ch then
         Delete (R, Length (R), Length (R));
      end if;
      if not TTY_In then
         Put_Out (-R & LF_Ch);
      end if;
      if not Graph_Text then
         Scr_Col := 0;
         Scr_Row := Integer'Min (Scr_Row + 1, V_Bot);
      end if;
      return Sub (-R, 0, 254);
   end Edit_Line;

   ----------------------------------------------------------------------------
   --  Valeurs numériques
   ----------------------------------------------------------------------------

   function Max_T (A, B : Character) return Character is
     (if A = '#' or B = '#' then '#' elsif A = '!' or B = '!' then '!' else '%');

   procedure Fix (Value : Long_Float; Kind : Character) is
      X : Long_Float := Value;
      T : Character := Kind;
   begin
      if not (abs X <= Max_Num) then
         Soft_Err (6);
         X := (if X < 0.0 then -Max_Num else Max_Num);
      end if;
      if T = '%' and (X < -32768.0 or X > 32767.0) then
         T := '!';
      end if;
      if T = '!' then
         X := Sng (X);
      end if;
      VN := X;
      VT := T;
   end Fix;

   procedure Fix_I (I : Long_Long_Integer) is
   begin
      Fix (Long_Float (I), '%');
   end Fix_I;

   procedure Need_Num is
   begin
      if VT = '$' then
         Err (13);
      end if;
   end Need_Num;

   procedure Set_V_Str (S : String) is
   begin
      VS := +S;
      VT := '$';
   end Set_V_Str;

   function To_Int return Integer is
   begin
      Need_Num;
      return C_Int (VN);
   end To_Int;

   function To_Byte return Integer is
      I : constant Integer := To_Int;
   begin
      if I < 0 or I > 255 then
         Err (5);
      end if;
      return I;
   end To_Byte;

   --  Lecture d'un nombre (constante, VAL, INPUT, READ) à partir de la position
   --  P. En mode Lenient, les espaces sont ignorés et le signe est permis.
   procedure Scan_Num (S : String; P : in out Natural; Lenient : Boolean;
                       Ok : out Boolean; X : out Long_Float; T : out Character)
   is
      function Ch return Character is
      begin
         if Lenient then
            while At0 (S, P) = ' ' or At0 (S, P) = TAB_Ch loop
               P := P + 1;
            end loop;
         end if;
         return Up (At0 (S, P));
      end Ch;

      P0  : constant Natural := P;
      Neg : Boolean := False;
      C   : Character;
   begin
      Ok := False;
      X := 0.0;
      T := '!';
      C := Ch;
      if Lenient and (C = '+' or C = '-') then
         Neg := C = '-';
         P := P + 1;
         C := Ch;
      end if;
      if C = '&' then
         declare
            B    : Integer := 8;
            L    : Integer := 0;
            D    : Integer;
         begin
            P := P + 1;
            C := Ch;
            if C = 'H' then
               B := 16;
               P := P + 1;
            elsif C = 'O' then
               P := P + 1;
            end if;
            loop
               C := Ch;
               D := (if C in '0' .. '9' then Character'Pos (C) - 48
                     elsif C in 'A' .. 'F' then Character'Pos (C) - 55
                     else 99);
               exit when D >= B;
               L := L * B + D;
               P := P + 1;
               Ok := True;
               if L > 65535 then
                  Err (6);
               end if;
            end loop;
            if L > 32767 then
               L := L - 65536;
            end if;
            X := Long_Float (L);
            T := '%';
         end;
      else
         declare
            M       : String (1 .. 20);
            NM      : Natural := 0;
            Dot     : Boolean := False;
            Exp_S   : Boolean := False;
            Dig     : Natural := 0;
            Frac    : Integer := 0;
            Exp_V   : Integer := 0;
            Exp_Neg : Boolean := False;
            Mark    : Natural;
         begin
            loop
               C := Ch;
               if Is_Digit (C) then
                  Ok := True;
                  if NM = 0 and C = '0' then
                     if Dot then
                        Frac := Frac + 1;
                     end if;
                  elsif NM < 20 then
                     NM := NM + 1;
                     M (NM) := C;
                     if Dot then
                        Frac := Frac + 1;
                     end if;
                  elsif not Dot then
                     Frac := Frac - 1;
                  end if;
                  if NM > 0 then
                     Dig := Dig + 1;
                  end if;
               elsif C = '.' and not Dot then
                  Dot := True;
               else
                  exit;
               end if;
               P := P + 1;
            end loop;
            if Ok and (C = 'E' or C = 'D') then
               Mark := P;
               P := P + 1;
               C := Ch;
               if C = '+' or C = '-' then
                  Exp_Neg := C = '-';
                  P := P + 1;
               end if;
               if Is_Digit (Ch) then
                  Exp_S := True;
                  if Up (At0 (S, Mark)) = 'D' then
                     T := '#';
                  end if;
                  while Is_Digit (Ch) loop
                     if Exp_V < 1000 then
                        Exp_V := Exp_V * 10 + Character'Pos (At0 (S, P)) - 48;
                     end if;
                     P := P + 1;
                  end loop;
                  if Exp_Neg then
                     Exp_V := -Exp_V;
                  end if;
               else
                  P := Mark;
               end if;
            end if;
            C := Ch;
            if not Lenient and (C = '%' or C = '!' or C = '#') then
               T := C;
               P := P + 1;
            elsif not Exp_S then
               if Dig > 7 then
                  T := '#';
               elsif not Dot then
                  T := '%';
               end if;
            end if;
            if NM > 0 then
               Exp_V := Exp_V - Frac;
               if NM + Exp_V > 39 then
                  Soft_Err (6);
                  X := Max_Num;
               elsif NM + Exp_V >= -38 then
                  X := Long_Float'Value (M (1 .. NM) & ".0E" & Img (Long_Long_Integer (Exp_V)));
               end if;
               if X > Max_Num then
                  X := Max_Num;
               end if;
            end if;
            if T = '%' and X > 32767.0 then
               if C = '%' and not Lenient then
                  Err (6);
               end if;
               T := '!';
            end if;
         end;
      end if;
      if not Ok then
         P := P0;
      end if;
      if Neg then
         X := -X;
      end if;
      if T = '%' then
         X := Long_Float (C_Int (X));
      elsif T = '!' then
         X := Sng (X);
      end if;
   end Scan_Num;

   ----------------------------------------------------------------------------
   --  Variables et tableaux
   ----------------------------------------------------------------------------

   function Elem_Size (T : Character) return Natural is
     (if T = '%' then 2 elsif T = '#' then 8 else 4);

   function Make_Arr (Name : String; Dims : Store_Access) return Natural is
      T     : constant Character := Name (Name'Last);
      Count : Long_Long_Integer := 1;
      S     : Store_Access;
   begin
      for I in 1 .. Dims.NDim loop
         if Dims.Dim (I) < Opt_Base then
            Err (9);
         end if;
         Count := Count * Long_Long_Integer (Dims.Dim (I) - Opt_Base + 1);
         if Count * Long_Long_Integer (Elem_Size (T)) > 65520 then
            Err (7);
         end if;
      end loop;
      S := new Store;
      S.T := T;
      S.NDim := Dims.NDim;
      S.Dim := Dims.Dim;
      S.Count := Natural (Count);
      S.D.Set_Length (Ada.Containers.Count_Type (Count));
      Stores.Append (S);
      Arr_Names.Insert (Name, Stores.Last_Index);
      return Stores.Last_Index;
   end Make_Arr;

   procedure Drop_Arr (Name : String) is
      Sid : constant Natural := Arr_Names.Element (Name);
      S   : Store_Access := Stores.Element (Sid);
   begin
      Free_Store (S);
      Stores.Replace_Element (Sid, null);
      Arr_Names.Delete (Name);
   end Drop_Arr;

   function Var_Ref (Name : String) return Ref is
      C : constant Name_Maps.Cursor := Var_Names.Find (Name);
      I : Natural;
   begin
      if Name_Maps.Has_Element (C) then
         return (0, Name_Maps.Element (C), Name (Name'Last));
      end if;
      Stores.Element (0).D.Append (Cell'(0.0, Null_Unbounded_String));
      I := Stores.Element (0).D.Last_Index;
      Var_Names.Insert (Name, I);
      return (0, I, Name (Name'Last));
   end Var_Ref;

   procedure Evaluate;

   --  Analyse d'une référence de variable (scalaire ou élément de tableau)
   function Get_Var_Ref return Ref is
   begin
      if not Is_Alpha (Next_Ch) then
         Syn_Err;
      end if;
      declare
         K     : constant String := Read_Name;
         C     : constant Character := Cur;
         Subs  : array (1 .. Max_Dim) of Integer;
         N     : Natural := 0;
         Sid   : Natural;
         S     : Store_Access;
         Index : Natural := 0;
      begin
         if C /= '(' and C /= '[' then
            return Var_Ref (K);
         end if;
         C_Pos := C_Pos + 1;
         loop
            if N >= Max_Dim then
               Err (9);
            end if;
            Evaluate;
            N := N + 1;
            Subs (N) := To_Int;
            exit when not Accept_Ch (',');
         end loop;
         if not (Accept_Ch (')') or else Accept_Ch (']')) then
            Syn_Err;
         end if;
         if Arr_Names.Contains (K) then
            Sid := Arr_Names.Element (K);
         else
            declare
               Def : aliased Store;
            begin
               Def.NDim := N;
               Def.Dim := (others => 10);
               Sid := Make_Arr (K, Def'Unchecked_Access);
            end;
         end if;
         S := Stores.Element (Sid);
         if S.NDim /= N then
            Err (9);
         end if;
         for I in 1 .. N loop
            if Subs (I) < Opt_Base or Subs (I) > S.Dim (I) then
               Err (9);
            end if;
            Index := Index * (S.Dim (I) - Opt_Base + 1) + Subs (I) - Opt_Base;
         end loop;
         return (Sid, Index, K (K'Last));
      end;
   end Get_Var_Ref;

   procedure Load_Ref (R : Ref) is
   begin
      VT := R.T;
      if R.T = '$' then
         VS := Get_Str (R);
      else
         VN := Get_Num (R);
      end if;
   end Load_Ref;

   --  Range l'accumulateur dans la variable
   procedure Store_Val (R : Ref) is
   begin
      if (R.T = '$') /= (VT = '$') then
         Err (13);
      end if;
      if R.T = '$' then
         Set_Str (R, VS);
      else
         Store_Num (R, VN);
      end if;
   end Store_Val;

   --  Accès aux octets d'un tableau numérique (GET, PUT et PALETTE USING)
   type Bytes4 is array (0 .. 3) of Unsigned_8;
   type Bytes8 is array (0 .. 7) of Unsigned_8;
   function To_B4 is new Ada.Unchecked_Conversion (Float, Bytes4);
   function From_B4 is new Ada.Unchecked_Conversion (Bytes4, Float);
   function To_B8 is new Ada.Unchecked_Conversion (Long_Float, Bytes8);
   function From_B8 is new Ada.Unchecked_Conversion (Bytes8, Long_Float);
   function To_U32 is new Ada.Unchecked_Conversion (Float, Unsigned_32);

   function Elem_Bytes (S : Store_Access; I : Natural) return Bytes8 is
      X : constant Long_Float := S.D.Element (I).N;
      B : Bytes8 := (others => 0);
   begin
      if S.T = '%' then
         declare
            V : constant Integer := Integer (Round_I (X)) mod 65536;
         begin
            B (0) := Unsigned_8 (V mod 256);
            B (1) := Unsigned_8 (V / 256);
         end;
      elsif S.T = '#' then
         B := To_B8 (X);
      else
         declare
            F : constant Bytes4 := To_B4 (Float (X));
         begin
            for J in F'Range loop
               B (J) := F (J);
            end loop;
         end;
      end if;
      return B;
   end Elem_Bytes;

   function Get_Byte (S : Store_Access; O : Natural) return Integer is
      Size : constant Natural := Elem_Size (S.T);
      I    : constant Natural := O / Size;
   begin
      if I >= S.Count then
         return 0;
      end if;
      return Integer (Elem_Bytes (S, I) (O mod Size));
   end Get_Byte;

   procedure Set_Byte (S : Store_Access; O : Natural; V : Integer) is
      Size : constant Natural := Elem_Size (S.T);
      I    : constant Natural := O / Size;
      B    : Bytes8;
      X    : Long_Float;
      W    : Integer;
   begin
      if I >= S.Count then
         return;
      end if;
      B := Elem_Bytes (S, I);
      B (O mod Size) := Unsigned_8 (V mod 256);
      if S.T = '%' then
         W := Integer (B (0)) + 256 * Integer (B (1));
         X := Long_Float (if W > 32767 then W - 65536 else W);
      elsif S.T = '#' then
         X := From_B8 (B);
      else
         X := Long_Float (From_B4 ((B (0), B (1), B (2), B (3))));
      end if;
      S.D.Reference (I).N := X;
   end Set_Byte;

   function Get_Int (S : Store_Access; O : Natural) return Integer is
      V : constant Integer := Get_Byte (S, O) + 256 * Get_Byte (S, O + 1);
   begin
      return (if V > 32767 then V - 65536 else V);
   end Get_Int;

   ----------------------------------------------------------------------------
   --  Fichiers
   ----------------------------------------------------------------------------

   EOF_Ch : constant Character := ASCII.SUB;

   function F_Peek (N : Positive) return Character is
      C : int;
   begin
      if Files (N).Look < 0 then
         C := C_Fgetc (Files (N).H);
         Files (N).Look := (if C < 0 then Character'Pos (EOF_Ch) else Integer (C));
      end if;
      return Character'Val (Files (N).Look);
   end F_Peek;

   function F_Get (N : Positive) return Character is
      C : constant Character := F_Peek (N);
   begin
      if C /= EOF_Ch then
         Files (N).Look := -1;
         Files (N).Cnt := Files (N).Cnt + 1;
      end if;
      return C;
   end F_Get;

   function F_Eof (N : Positive) return Boolean is
   begin
      return F_Peek (N) = EOF_Ch;
   end F_Eof;

   function Is_Open (N : Integer) return Boolean is
     (N in 1 .. Max_File and then Files (N).H /= Null_Address);

   function Check_File (N : Integer; M : Character) return Positive is
      Mode : Character;
   begin
      if not Is_Open (N) then
         Err (52);
      end if;
      Mode := Files (N).Mode;
      if (M = 'I' and Mode /= 'I') or (M = 'O' and Mode /= 'O' and Mode /= 'A')
        or (M = 'R' and Mode /= 'R')
      then
         Err (54);
      end if;
      return N;
   end Check_File;

   function File_Length (N : Positive) return Long_Float is
      Here, Size : long;
      R : int;
      pragma Unreferenced (R);
   begin
      R := C_Fflush (Files (N).H);
      Here := C_Ftell (Files (N).H);
      R := C_Fseek (Files (N).H, 0, 2);
      Size := C_Ftell (Files (N).H);
      R := C_Fseek (Files (N).H, Here, 0);
      return Long_Float (Size);
   end File_Length;

   --  Retire les champs FIELD d'un fichier (N) ou d'une variable (R)
   procedure Drop_Fields (N : Natural; All_Refs : Boolean; R : Ref) is
   begin
      for I in reverse 0 .. Integer (Fields.Length) - 1 loop
         declare
            F : constant Field_Rec := Fields.Element (I);
         begin
            if (N = 0 or F.F = N) and (All_Refs or F.R = R) then
               Fields.Delete (I);
            end if;
         end;
      end loop;
   end Drop_Fields;

   procedure Close_File (N : Positive) is
      R : int;
      pragma Unreferenced (R);
   begin
      if not Is_Open (N) then
         return;
      end if;
      R := C_Fclose (Files (N).H);
      if Files (N).Mode = 'R' then
         Drop_Fields (N, True, (others => <>));
      end if;
      Files (N) := (others => <>);
   end Close_File;

   procedure Close_All is
   begin
      for N in Files'Range loop
         Close_File (N);
      end loop;
   end Close_All;

   function Exists (Path : String) return Boolean is
   begin
      return Path /= "" and then Dirs.Exists (Path);
   exception
      when others => return False;
   end Exists;

   function Is_Dir (Path : String) return Boolean is
      use type Dirs.File_Kind;
   begin
      return Exists (Path) and then Dirs.Kind (Path) = Dirs.Directory;
   exception
      when others => return False;
   end Is_Dir;

   --  Sépare un chemin en répertoire (avec « / ») et nom
   function Dir_Part (Path : String) return String is
   begin
      for I in reverse Path'Range loop
         if Path (I) = '/' then
            return Path (Path'First .. I);
         end if;
      end loop;
      return "";
   end Dir_Part;

   function Base_Part (Path : String) return String is
      D : constant String := Dir_Part (Path);
   begin
      return Path (Path'First + D'Length .. Path'Last);
   end Base_Part;

   --  Code d'erreur BASIC selon la cause d'un échec d'accès au système
   function IO_Error (Path : String) return Integer is
      D : constant String := Dir_Part (Path);
   begin
      if D /= "" and then not Is_Dir (D) then
         return 76;
      elsif Is_Dir (Path) then
         return 75;
      elsif not Exists (Path) then
         return 53;
      end if;
      return 70;
   end IO_Error;

   package Name_Sets is new Ada.Containers.Indefinite_Ordered_Maps (String, Boolean);

   --  Noms d'un répertoire, triés (la valeur indique un sous-répertoire)
   function List_Dir (Dir : String) return Name_Sets.Map is
      use type Dirs.File_Kind;
      R      : Name_Sets.Map;
      Search : Dirs.Search_Type;
      E      : Dirs.Directory_Entry_Type;
   begin
      Dirs.Start_Search (Search, (if Dir = "" then "." else Dir), "");
      while Dirs.More_Entries (Search) loop
         Dirs.Get_Next_Entry (Search, E);
         begin
            declare
               N : constant String := Dirs.Simple_Name (E);
            begin
               if N /= "." and N /= ".." then
                  R.Include (N, Dirs.Kind (E) = Dirs.Directory);
               end if;
            end;
         exception
            when others => null;
         end;
      end loop;
      Dirs.End_Search (Search);
      return R;
   exception
      when others => return R;
   end List_Dir;

   --  Sous DOS les noms ne tiennent pas compte de la casse
   function Find_File (Name : String) return String is
   begin
      if Exists (Name) or Name = "" then
         return Name;
      end if;
      for C in List_Dir (Dir_Part (Name)).Iterate loop
         if Upper (Name_Sets.Key (C)) = Upper (Base_Part (Name)) then
            return Dir_Part (Name) & Name_Sets.Key (C);
         end if;
      end loop;
      return Name;
   end Find_File;

   function Read_Whole (Path : String; Data : out US) return Boolean is
      H   : System.Address;
      Buf : String (1 .. 4096);
      N   : size_t;
      R   : int;
      pragma Unreferenced (R);
   begin
      Data := Null_Unbounded_String;
      if not Exists (Path) or else Is_Dir (Path) then
         return False;
      end if;
      H := C_Fopen (To_C (Path), To_C ("rb"));
      if H = Null_Address then
         return False;
      end if;
      loop
         N := C_Fread (Buf'Address, 1, Buf'Length, H);
         exit when N = 0;
         Append (Data, Buf (1 .. Integer (N)));
         exit when Length (Data) > 2_000_000;
      end loop;
      R := C_Fclose (H);
      return True;
   end Read_Whole;

   function Write_Whole (Path, Data : String) return Boolean is
      H  : System.Address;
      OK : Boolean;
   begin
      if Path = "" or else Is_Dir (Path) then
         return False;
      end if;
      H := C_Fopen (To_C (Path), To_C ("wb"));
      if H = Null_Address then
         return False;
      end if;
      F_Write (H, Data, OK);
      return C_Fclose (H) = 0 and OK;
   end Write_Whole;

   ----------------------------------------------------------------------------
   --  Mémoire simulée et nombres au format Microsoft
   ----------------------------------------------------------------------------

   function Peek_B (A : Integer) return Integer is (Integer (Mem (A mod 65536)));

   procedure Poke_B (A, B : Integer) is
   begin
      Mem (A mod 65536) := Unsigned_8 (B mod 256);
   end Poke_B;

   function MBF_To_Num (S : String; N : Positive) return Long_Float is
      E : constant Integer := Character'Pos (At0 (S, N));
      M : Long_Float := 0.0;
      B : Integer;
   begin
      if E = 0 then
         return 0.0;
      end if;
      for I in 0 .. N - 1 loop
         B := Character'Pos (At0 (S, I));
         if I = N - 1 and B < 128 then
            B := B + 128;
         end if;
         M := (M + Long_Float (B)) / 256.0;
      end loop;
      M := M * 2.0 ** (E - 128);
      return (if Character'Pos (At0 (S, N - 1)) >= 128 then -M else M);
   end MBF_To_Num;

   function Num_To_MBF (Value : Long_Float; N : Positive) return String is
      S : String (1 .. N + 1) := (others => NUL);
      X : Long_Float := abs Value;
      E : Integer := 128;
      B : Integer;
   begin
      if Value = 0.0 then
         return S;
      end if;
      while X >= 1.0 loop
         X := X / 2.0;
         E := E + 1;
      end loop;
      while X < 0.5 loop
         X := X * 2.0;
         E := E - 1;
      end loop;
      if E > 0 and E < 256 then
         for I in reverse 1 .. N loop
            X := X * 256.0;
            B := Integer (Long_Float'Truncation (X));
            X := X - Long_Float (B);
            S (I) := Character'Val (B);
         end loop;
         B := Character'Pos (S (N)) mod 128;
         S (N) := Character'Val (B + (if Value < 0.0 then 128 else 0));
         S (N + 1) := Character'Val (E);
      end if;
      return S;
   end Num_To_MBF;

   --  Générateur aléatoire du GW-BASIC (congruentiel sur 24 bits)
   function Do_Rnd (X : Long_Float) return Long_Float is
      L : Unsigned_32;
   begin
      if X < 0.0 then
         L := To_U32 (Float (X));
         Rnd_X := Unsigned_64
           ((L and 16#FFFF#)
            or Shift_Left ((Shift_Right (L, 16) and 16#7F#)
                           or (Shift_Right (L, 24) and 16#80#), 16));
      end if;
      if X /= 0.0 then
         Rnd_X := (Rnd_X * 214013 + 2531011) mod 16777216;
      end if;
      return Long_Float (Rnd_X) / 16777216.0;
   end Do_Rnd;

   ----------------------------------------------------------------------------
   --  Coordonnées graphiques
   ----------------------------------------------------------------------------

   function SX (X : Integer) return Integer is (X - VOX);
   function SY (Y : Integer) return Integer is (Y - VOY);

   function G_Color (C : Integer) return Integer is
      CGA : constant array (0 .. 3) of Integer := (0, 3, 5, 15);
   begin
      if G_Mode = 1 then
         return CGA (C mod 4);
      elsif G_Mode = 2 then
         return (if C /= 0 then 15 else 0);
      end if;
      return C mod 16;
   end G_Color;

   function Log_Color (P : Integer) return Integer is
      I : Integer := 0;
   begin
      while I < 15 and then G_Color (I) /= P loop
         I := I + 1;
      end loop;
      return I;
   end Log_Color;

   function V_Wid return Integer is (if View_On then VX2 - VX1 + 1 else GW_W);
   function V_Hgt return Integer is (if View_On then VY2 - VY1 + 1 else GW_H);

   function Clip (X : Long_Float) return Integer is
     (Integer (Round_I (Long_Float'Max (-32000.0, Long_Float'Min (32000.0, X)))));

   function Map_X (X : Long_Float) return Integer is
   begin
      if Win_On then
         return Clip ((X - WX1) * Long_Float (V_Wid - 1) / (WX2 - WX1)
                      + Long_Float (VOX));
      end if;
      return Clip (X);
   end Map_X;

   function Map_Y (Y : Long_Float) return Integer is
      D : Long_Float;
   begin
      if Win_On then
         D := (if Win_Scr then Y - WY1 else WY2 - Y);
         return Clip (D * Long_Float (V_Hgt - 1) / (WY2 - WY1) + Long_Float (VOY));
      end if;
      return Clip (Y);
   end Map_Y;

   function Un_X (L : Integer) return Long_Float is
   begin
      if not Win_On then
         return Long_Float (L);
      end if;
      return Long_Float (L - VOX) * (WX2 - WX1)
        / Long_Float (Integer'Max (1, V_Wid - 1)) + WX1;
   end Un_X;

   function Un_Y (L : Integer) return Long_Float is
      V : Long_Float;
   begin
      if not Win_On then
         return Long_Float (L);
      end if;
      V := Long_Float (L - VOY) * (WY2 - WY1) / Long_Float (Integer'Max (1, V_Hgt - 1));
      return (if Win_Scr then V + WY1 else WY2 - V);
   end Un_Y;

   function Secs return Long_Float is
      Y  : Ada.Calendar.Year_Number;
      M  : Ada.Calendar.Month_Number;
      D  : Ada.Calendar.Day_Number;
      S  : Ada.Calendar.Day_Duration;
   begin
      Ada.Calendar.Split (Ada.Calendar.Clock, Y, M, D, S);
      return Floor (Long_Float (S) * 100.0) / 100.0;
   end Secs;

   --  Date du jour (« mm-jj-aaaa ») ou heure (« hh:mm:ss »)
   function Date_Time (Is_Date : Boolean) return String is
      Y  : Ada.Calendar.Year_Number;
      M  : Ada.Calendar.Month_Number;
      D  : Ada.Calendar.Day_Number;
      S  : Ada.Calendar.Day_Duration;
      T  : Integer;
   begin
      Ada.Calendar.Split (Ada.Calendar.Clock, Y, M, D, S);
      if Is_Date then
         return Img2 (M) & "-" & Img2 (D) & "-" & Img (Long_Long_Integer (Y));
      end if;
      T := Integer (Long_Float'Floor (Long_Float (S)));
      return Img2 (T / 3600) & ":" & Img2 (T / 60 mod 60) & ":" & Img2 (T mod 60);
   end Date_Time;

   --  VARPTR : clé de 16 bits identifiant l'adresse d'une variable
   function Ptr_Key (Id : String) return Integer is
   begin
      if not Ptr_Keys.Contains (Id) then
         Ptr_Keys.Insert (Id, (16#1000# + 8 * Natural (Ptr_Keys.Length)) mod 65536);
      end if;
      return Ptr_Keys.Element (Id);
   end Ptr_Key;

   function Ref_Id (R : Ref) return String is
     (Img (Long_Long_Integer (R.Sid)) & ":" & Img (Long_Long_Integer (R.Idx)));

   --  Variable désignée dans une chaîne DRAW ou PLAY par VARPTR$ ou par nom
   function Sub_Ref (S : String; I : in out Natural; R : out Ref) return Boolean is
      Found : Boolean := False;
      K     : US;
      C     : constant Character := At0 (S, I);
   begin
      R := (others => <>);
      if I + 2 < S'Length
        and then (Character'Pos (C) in 2 .. 4 or else Character'Pos (C) = 8)
      then
         if Var_Ptrs.Contains (Sub (S, I, 3)) then
            R := Var_Ptrs.Element (Sub (S, I, 3));
            Found := True;
         end if;
         I := I + 3;
      else
         while I < S'Length
           and then (Is_Name (Up (At0 (S, I))) or Is_Type (At0 (S, I)))
         loop
            Append (K, Up (At0 (S, I)));
            I := I + 1;
         end loop;
         if Length (K) > 0 and then Is_Alpha (Element (K, 1)) then
            if not Is_Type (Element (K, Length (K))) then
               Append (K, Def_T (Element (K, 1)));
            end if;
            if Var_Names.Contains (-K) then
               R := Var_Ref (-K);
               Found := True;
            end if;
         end if;
      end if;
      if At0 (S, I) = ';' then
         I := I + 1;
      end if;
      return Found;
   end Sub_Ref;

   function Sub_Num (S : String; I : in out Natural) return Integer is
      R : Ref;
   begin
      if Sub_Ref (S, I, R) and then R.T /= '$' then
         return C_Int (Get_Num (R));
      end if;
      return 0;
   end Sub_Num;

   function Env_Get (Name : String) return String is
      N : constant String := Upper (Name);
   begin
      if Env_Map.Contains (N) then
         return Env_Map.Element (N);
      elsif N /= "" and then Env_Vars.Exists (N) then
         return Sub (Env_Vars.Value (N), 0, 255);
      end if;
      return "";
   end Env_Get;

   --  N-ième variable d'environnement, sous la forme « NOM=valeur »
   function Env_Nth (N : Integer) return String is
      use Interfaces.C.Strings;
      type Env_Ptrs is array (0 .. 4095) of chars_ptr;
      pragma Convention (C, Env_Ptrs);
      type Env_Access is access all Env_Ptrs;
      pragma Convention (C, Env_Access);
      Environ : Env_Access;
      pragma Import (C, Environ, "environ");
   begin
      if N < 1 or N > 4096 then
         return "";
      end if;
      for I in 0 .. N - 1 loop
         if Environ (I) = Null_Ptr then
            return "";
         end if;
      end loop;
      return Sub (Value (Environ (N - 1)), 0, 255);
   end Env_Nth;

   ----------------------------------------------------------------------------
   --  Évaluation des expressions
   ----------------------------------------------------------------------------

   procedure Eval_Log (Lev : Natural);
   procedure Eval_Rel;
   procedure Eval_Add;
   procedure Eval_Mod;
   procedure Eval_Int_Div;
   procedure Eval_Mul;
   procedure Eval_Neg;
   procedure Eval_Pow;
   procedure Eval_Primary;
   procedure Eval_Func (T : Integer);
   procedure Numeric_Func (T : Integer);
   procedure Call_Fn;

   procedure Evaluate is
   begin
      Ev_Depth := Ev_Depth + 1;
      if Ev_Depth > 30 then
         Err (7);
      end if;
      Eval_Log (0);
      Ev_Depth := Ev_Depth - 1;
   end Evaluate;

   function Eval_S return String is
   begin
      Evaluate;
      if VT /= '$' then
         Err (13);
      end if;
      return -VS;
   end Eval_S;

   function Eval_N return Long_Float is
   begin
      Evaluate;
      Need_Num;
      return VN;
   end Eval_N;

   function Eval_I return Integer is
   begin
      Evaluate;
      return To_Int;
   end Eval_I;

   function Eval_B return Integer is
   begin
      Evaluate;
      return To_Byte;
   end Eval_B;

   function U32 (I : Integer) return Unsigned_32 is
     (Unsigned_32'Mod (Long_Long_Integer (I)));

   function S32 (U : Unsigned_32) return Long_Long_Integer is
     (if U >= 16#8000_0000# then Long_Long_Integer (U) - 2 ** 32
      else Long_Long_Integer (U));

   --  AND, OR, XOR, EQV et IMP (NOT est traité comme opérande)
   procedure Eval_Log (Lev : Natural) is
      Ops : constant array (0 .. 4) of Integer := (kIMP, kEQV, kXOR, kOR, kAND);
      A, B : Unsigned_32;

      procedure Operand is
      begin
         if Lev = 4 then
            Eval_Rel;
         else
            Eval_Log (Lev + 1);
         end if;
      end Operand;
   begin
      Operand;
      while Accept_Tok (Ops (Lev)) loop
         A := U32 (To_Int);
         Operand;
         B := U32 (To_Int);
         case Lev is
            when 0 => A := (not A) or B;
            when 1 => A := not (A xor B);
            when 2 => A := A xor B;
            when 3 => A := A or B;
            when others => A := A and B;
         end case;
         Fix_I (S32 (A));
      end loop;
   end Eval_Log;

   --  Opérateurs relationnels : = <> >< < > <= =< >= =>
   procedure Eval_Rel is
      Op, Cmp : Unsigned_32;
      C       : Character;
      D       : Integer;
      LS      : US;
      LN      : Long_Float;
   begin
      Eval_Add;
      loop
         Op := 0;
         loop
            C := Next_Ch;
            if C = '<' then
               Op := Op or 1;
            elsif C = '=' then
               Op := Op or 2;
            elsif C = '>' then
               Op := Op or 4;
            else
               exit;
            end if;
            C_Pos := C_Pos + 1;
         end loop;
         exit when Op = 0;
         if VT = '$' then
            LS := VS;
            Eval_Add;
            if VT /= '$' then
               Err (13);
            end if;
            D := (if LS < VS then -1 elsif LS = VS then 0 else 1);
         else
            LN := VN;
            Eval_Add;
            Need_Num;
            D := (if LN < VN then -1 elsif LN = VN then 0 else 1);
         end if;
         Cmp := (if D < 0 then 1 elsif D = 0 then 2 else 4);
         Fix_I (if (Op and Cmp) /= 0 then -1 else 0);
      end loop;
   end Eval_Rel;

   procedure Eval_Add is
      C  : Character;
      LS : US;
      LN : Long_Float;
      LTy : Character;
   begin
      Eval_Mod;
      loop
         C := Next_Ch;
         exit when C /= '+' and C /= '-';
         C_Pos := C_Pos + 1;
         if VT = '$' then
            if C = '-' then
               Err (13);
            end if;
            LS := VS;
            Eval_Mod;
            if VT /= '$' then
               Err (13);
            end if;
            if Length (LS) + Length (VS) > 255 then
               Err (15);
            end if;
            VS := LS & VS;
         else
            LN := VN;
            LTy := VT;
            Eval_Mod;
            Need_Num;
            Fix ((if C = '+' then LN + VN else LN - VN), Max_T (LTy, VT));
         end if;
      end loop;
   end Eval_Add;

   procedure Int_Result (A, B : Integer; Is_Mod : Boolean) is
   begin
      if B = 0 then
         Soft_Err (11);
         Fix_I (if A < 0 then -32768 else 32767);
      elsif Is_Mod then
         Fix_I (Long_Long_Integer (A rem B));
      else
         Fix_I (Long_Long_Integer (A / B));
      end if;
   end Int_Result;

   procedure Eval_Mod is
      A : Integer;
   begin
      Eval_Int_Div;
      while Accept_Tok (kMOD) loop
         A := To_Int;
         Eval_Int_Div;
         Int_Result (A, To_Int, True);
      end loop;
   end Eval_Mod;

   procedure Eval_Int_Div is
      A : Integer;
   begin
      Eval_Mul;
      while Next_Ch = '\' loop
         C_Pos := C_Pos + 1;
         A := To_Int;
         Eval_Mul;
         Int_Result (A, To_Int, False);
      end loop;
   end Eval_Int_Div;

   procedure Eval_Mul is
      C   : Character;
      L   : Long_Float;
      LTy : Character;
   begin
      Eval_Neg;
      loop
         C := Next_Ch;
         exit when C /= '*' and C /= '/';
         C_Pos := C_Pos + 1;
         Need_Num;
         L := VN;
         LTy := VT;
         Eval_Neg;
         Need_Num;
         if C = '*' then
            Fix (L * VN, Max_T (LTy, VT));
         else
            LTy := (if Max_T (LTy, VT) = '#' then '#' else '!');
            if VN = 0.0 then
               Soft_Err (11);
               Fix ((if L < 0.0 then -Max_Num else Max_Num), LTy);
            else
               Fix (L / VN, LTy);
            end if;
         end if;
      end loop;
   end Eval_Mul;

   procedure Eval_Neg is
      C : constant Character := Next_Ch;
   begin
      if C = '-' then
         C_Pos := C_Pos + 1;
         Eval_Neg;
         Need_Num;
         Fix (-VN, VT);
      elsif C = '+' then
         C_Pos := C_Pos + 1;
         Eval_Neg;
      else
         Eval_Pow;
      end if;
   end Eval_Neg;

   function Do_Pow (Base, Y : Long_Float) return Long_Float is
      X   : Long_Float := Base;
      Neg : Boolean := False;
      T, R, B : Long_Float;
      N   : Integer;
   begin
      if Y = 0.0 then
         return 1.0;
      end if;
      if X = 0.0 then
         if Y > 0.0 then
            return 0.0;
         end if;
         Soft_Err (11);
         return Max_Num;
      end if;
      if X < 0.0 then
         if Floor (Y) /= Y then
            Err (5);
         end if;
         X := -X;
         Neg := Long_Float'Remainder (abs Y, 2.0) /= 0.0;
      end if;
      T := Y * Math.Log (X);
      if T > 88.03 then
         Soft_Err (6);
         R := Max_Num;
      elsif T < -104.0 then
         R := 0.0;
      elsif Floor (Y) = Y and abs Y <= 64.0 then
         N := Integer (abs Y);
         R := 1.0;
         B := X;
         while N > 0 loop
            if N mod 2 = 1 then
               R := R * B;
            end if;
            N := N / 2;
            if N > 0 then
               B := B * B;
            end if;
         end loop;
         if Y < 0.0 then
            R := 1.0 / R;
         end if;
      else
         R := Math.Exp (T);
      end if;
      return (if Neg then -R else R);
   end Do_Pow;

   procedure Eval_Pow is
      L   : Long_Float;
      LTy : Character;
      C   : Character;
   begin
      Eval_Primary;
      while Next_Ch = '^' loop
         C_Pos := C_Pos + 1;
         Need_Num;
         L := VN;
         LTy := VT;
         C := Next_Ch;
         if C = '-' or C = '+' then
            Eval_Neg;
         else
            Eval_Primary;
         end if;
         Need_Num;
         LTy := (if Max_T (LTy, VT) = '#' then '#' else '!');
         Fix (Do_Pow (L, VN), LTy);
      end loop;
   end Eval_Pow;

   --  Lit une constante chaîne à partir du guillemet courant
   function Quoted return String is
      P : Natural;
   begin
      C_Pos := C_Pos + 1;
      P := C_Pos;
      while C_Pos < CL_Len and then Cur /= '"' loop
         C_Pos := C_Pos + 1;
      end loop;
      return S : constant String := Sub (CL (1 .. CL_Len), P, C_Pos - P) do
         if C_Pos < CL_Len then
            C_Pos := C_Pos + 1;
         end if;
      end return;
   end Quoted;

   procedure Eval_Primary is
      C  : constant Character := Next_Ch;
      Ok : Boolean;
      X  : Long_Float;
      T  : Character;
   begin
      if Is_Digit (C) or C = '.' or C = '&' then
         Scan_Num (CL (1 .. CL_Len), C_Pos, False, Ok, X, T);
         if not Ok then
            Syn_Err;
         end if;
         VN := X;
         VT := T;
      elsif C = '"' then
         Set_V_Str (Quoted);
      elsif C = '(' then
         C_Pos := C_Pos + 1;
         Evaluate;
         Expect (')');
      elsif Is_Alpha (C) then
         Load_Ref (Get_Var_Ref);
      elsif Character'Pos (C) >= 16#81# then
         declare
            Tk : constant Integer := Tok_At (C_Pos);
         begin
            Skip_Tok;
            Eval_Func (Tk);
         end;
      elsif C = NUL or C = ':' then
         Err (22);
      else
         Syn_Err;
      end if;
   end Eval_Primary;

   --  Appel d'une fonction définie par DEF FN
   procedure Call_Fn is
   begin
      if not Is_Alpha (Next_Ch) then
         Syn_Err;
      end if;
      declare
         K : constant String := Read_Name;
         Args : array (1 .. Max_Parm) of Cell;
         Kinds : array (1 .. Max_Parm) of Character := (others => '!');
         N_Args : Natural := 0;
         Old_Ref : array (1 .. Max_Parm) of Ref;
         Old_Val : array (1 .. Max_Parm) of Cell;
         N : Natural := 0;
         Save_Line : constant String := CL (1 .. CL_Len);
         Save_Ptr  : constant Natural := Cur_Ptr;
         Save_Pos  : Natural;
         F : Fn_Rec;

         procedure Restore is
         begin
            for I in reverse 1 .. N loop
               Set_Num (Old_Ref (I), Old_Val (I).N);
               Set_Str (Old_Ref (I), Old_Val (I).S);
            end loop;
            Set_Line (Save_Line);
            Cur_Ptr := Save_Ptr;
            C_Pos := Save_Pos;
            Fn_Depth := Fn_Depth - 1;
         end Restore;
      begin
         if not Fn_Names.Contains (K) then
            Err (18);
         end if;
         F := Fn_List.Element (Fn_Names.Element (K));
         if Fn_Depth >= 8 then
            Err (7);
         end if;
         if Accept_Ch ('(') then
            loop
               if N_Args >= Max_Parm then
                  Syn_Err;
               end if;
               Evaluate;
               N_Args := N_Args + 1;
               Kinds (N_Args) := VT;
               Args (N_Args) := (N => VN, S => VS);
               exit when not Accept_Ch (',');
            end loop;
            Expect (')');
         end if;
         Save_Pos := C_Pos;
         Fn_Depth := Fn_Depth + 1;
         begin
            Load_Line (F.LP);
            C_Pos := F.Pos;
            if Accept_Ch ('(') then
               loop
                  if N >= N_Args then
                     Syn_Err;
                  end if;
                  declare
                     R : constant Ref := Get_Var_Ref;
                  begin
                     if (R.T = '$') /= (Kinds (N + 1) = '$') then
                        Err (13);
                     end if;
                     Old_Ref (N + 1) := R;
                     Old_Val (N + 1) := (N => Get_Num (R), S => Get_Str (R));
                     N := N + 1;
                     if R.T = '$' then
                        Set_Str (R, Args (N).S);
                     else
                        Store_Num (R, Args (N).N);
                     end if;
                  end;
                  exit when not Accept_Ch (',');
               end loop;
               Expect (')');
            end if;
            if N /= N_Args then
               Syn_Err;
            end if;
            Expect ('=');
            Evaluate;
         exception
            when others =>
               Restore;
               raise;
         end;
         Restore;
         if (VT = '$') /= (K (K'Last) = '$') then
            Err (13);
         end if;
         if VT /= '$' then
            if K (K'Last) = '%' then
               Fix_I (Long_Long_Integer (C_Int (VN)));
            else
               Fix (VN, K (K'Last));
            end if;
         end if;
      end;
   end Call_Fn;

   procedure Dollar is
   begin
      if Cur /= '$' then
         Syn_Err;
      end if;
      C_Pos := C_Pos + 1;
   end Dollar;

   --  Fonctions prédéfinies
   procedure Eval_Func (T : Integer) is
   begin
      case T is
         when kFN =>
            Call_Fn;
         when kNOT =>
            Eval_Rel;
            Fix_I (S32 (not U32 (To_Int)));
         when kERL =>
            Fix (Long_Float (Err_Lin), '!');
         when kERR =>
            Fix_I (Long_Long_Integer (Err_Num));
         when kCSRLIN =>
            Fix_I (Long_Long_Integer (if Graph_Text then G_Row + 1 else Scr_Row));
         when kINKEY =>
            Set_V_Str (In_Key);
         when kTIMER =>
            Fix (Secs, '!');
         when kPMAP =>
            declare
               X : Long_Float;
               N : Integer;
            begin
               Expect ('(');
               X := Eval_N;
               Expect (',');
               N := Eval_I;
               Expect (')');
               case N is
                  when 0 => Fix_I (Long_Long_Integer (Map_X (X)));
                  when 1 => Fix_I (Long_Long_Integer (Map_Y (X)));
                  when 2 => Fix (Un_X (Clip (X)), '!');
                  when 3 => Fix (Un_Y (Clip (X)), '!');
                  when others => Err (5);
               end case;
            end;
         when kDATE =>
            Set_V_Str (Date_Time (True));
         when kTIME =>
            Set_V_Str (Date_Time (False));
         when kERDEV =>
            if Cur = '$' then
               C_Pos := C_Pos + 1;
               Set_V_Str ("");
            else
               Fix_I (0);
            end if;
         when kENVIRON =>
            Dollar;
            Expect ('(');
            Evaluate;
            Expect (')');
            if VT = '$' then
               Set_V_Str (Env_Get (-VS));
            else
               Set_V_Str (Env_Nth (To_Int));
            end if;
         when kINPUT =>      --  INPUT$(n[,#f])
            declare
               N, K : Integer;
               S    : US;
               Ig   : Boolean;
            begin
               Dollar;
               Expect ('(');
               N := Eval_B;
               if N = 0 then
                  Err (5);
               end if;
               K := 0;
               if Accept_Ch (',') then
                  Ig := Accept_Ch ('#');
                  K := Check_File (Eval_I, 'I');
               end if;
               Expect (')');
               for I in 1 .. N loop
                  if K > 0 then
                     if F_Eof (K) then
                        Err (62);
                     end if;
                     Append (S, F_Get (K));
                  else
                     Append (S, Get_Key);
                  end if;
               end loop;
               Set_V_Str (-S);
            end;
         when kSTRING =>
            declare
               N : Integer;
               C : Character;
            begin
               Expect ('(');
               N := Eval_B;
               Expect (',');
               Evaluate;
               if VT = '$' then
                  if Length (VS) = 0 then
                     Err (5);
                  end if;
                  C := Element (VS, 1);
               else
                  C := Character'Val (To_Byte);
               end if;
               Expect (')');
               Set_V_Str (Rep (C, N));
            end;
         when kINSTR =>
            declare
               N : Integer := 1;
               I : Integer := 0;
               S, Find : US;
            begin
               Expect ('(');
               Evaluate;
               if VT /= '$' then
                  N := To_Int;
                  if N < 1 or N > 255 then
                     Err (5);
                  end if;
                  Expect (',');
                  S := +Eval_S;
               else
                  S := VS;
               end if;
               Expect (',');
               Find := +Eval_S;
               Expect (')');
               if N <= Length (S) then
                  if Length (Find) = 0 then
                     I := N;
                  else
                     I := Index (S, -Find, From => N);
                  end if;
               end if;
               Fix_I (Long_Long_Integer (I));
            end;
         when kLEFT | kRIGHT | kMID =>
            declare
               S : US;
               N : Integer;
               I : Integer := 255;
            begin
               Expect ('(');
               S := +Eval_S;
               Expect (',');
               N := Eval_B;
               if T = kMID then
                  if N = 0 then
                     Err (5);
                  end if;
                  if Accept_Ch (',') then
                     I := Eval_B;
                  end if;
               end if;
               Expect (')');
               if T = kLEFT then
                  Set_V_Str (Sub (-S, 0, N));
               elsif T = kRIGHT then
                  Set_V_Str (Sub (-S, Length (S) - N, N));
               else
                  Set_V_Str (Sub (-S, N - 1, I));
               end if;
            end;
         when kRND =>
            declare
               X : Long_Float := 1.0;
            begin
               if Accept_Ch ('(') then
                  X := Eval_N;
                  Expect (')');
               end if;
               Fix (Do_Rnd (X), '!');
            end;
         when kPOINT =>
            declare
               X, Y : Long_Float;
               I, N : Integer;
            begin
               Expect ('(');
               X := Eval_N;
               if Accept_Ch (',') then
                  Y := Eval_N;
                  Expect (')');
                  if not In_Graph then
                     Err (5);
                  end if;
                  I := SX (Map_X (X));
                  N := SY (Map_Y (Y));
                  if I < 0 or N < 0 or I >= GW_W or N >= GW_H then
                     Fix_I (-1);
                  else
                     Fix_I (Long_Long_Integer (Log_Color (Get_Pixel (I, N))));
                  end if;
               else
                  Expect (')');
                  case Round_I (X) is
                     when 0 => Fix_I (Long_Long_Integer (GLX));
                     when 1 => Fix_I (Long_Long_Integer (GLY));
                     when 2 => Fix (Un_X (GLX), '!');
                     when 3 => Fix (Un_Y (GLY), '!');
                     when others => Err (5);
                  end case;
               end if;
            end;
         when kSCREEN =>     --  SCREEN(ligne,colonne[,z])
            declare
               N, K : Integer;
               I    : Integer := 0;
            begin
               Expect ('(');
               N := Eval_I;
               Expect (',');
               K := Eval_I;
               if Accept_Ch (',') then
                  I := Eval_I;
               end if;
               Expect (')');
               if N < 1 or N > 25 or K < 1 or K > Scr_W then
                  Err (5);
               end if;
               Fix_I (if I /= 0 then 7 else 32);
            end;
         when kVARPTR =>
            declare
               Str : constant Boolean := Cur = '$';
               N   : Integer;
               R   : Ref;
               H   : Integer;
               Code : Character;
            begin
               if Str then
                  C_Pos := C_Pos + 1;
               end if;
               Expect ('(');
               if not Str and then Accept_Ch ('#') then
                  N := Check_File (Eval_I, ' ');
                  Expect (')');
                  Fix (Long_Float (Ptr_Key ("#" & Img (Long_Long_Integer (N)))), '!');
               else
                  R := Get_Var_Ref;
                  Expect (')');
                  H := Ptr_Key (Ref_Id (R));
                  if not Str then
                     Fix (Long_Float (H), '!');
                  else
                     Code := Character'Val (if R.T = '%' then 2 elsif R.T = '$' then 3
                                            elsif R.T = '!' then 4 else 8);
                     declare
                        S : constant String :=
                          Code & Character'Val (H mod 256) & Character'Val (H / 256);
                     begin
                        Var_Ptrs.Include (S, R);
                        Set_V_Str (S);
                     end;
                  end if;
               end if;
            end;
         when kUSR =>
            if Is_Digit (Cur) then
               C_Pos := C_Pos + 1;
            end if;
            Expect ('(');
            Evaluate;
            Expect (')');
            Err (5);         --  Pas de langage machine
         when kIOCTL =>
            declare
               N  : Integer;
               Ig : Boolean;
            begin
               if Cur = '$' then
                  C_Pos := C_Pos + 1;
               end if;
               Expect ('(');
               Ig := Accept_Ch ('#');
               N := Check_File (Eval_I, ' ');
               Expect (')');
               Err (5);
            end;
         when kLTRIM .. kTRIM =>
            declare
               S : US;
            begin
               Expect ('(');
               S := +Eval_S;
               Expect (')');
               if T /= kLTRIM + 1 then
                  S := +LT (-S);
               end if;
               if T /= kLTRIM then
                  S := +RT (-S);
               end if;
               Set_V_Str (-S);
            end;
         when kPLAY | kPEN | 160 | kSTRIG | kEXTERR =>
            declare
               N : Integer;
            begin
               Expect ('(');
               N := Eval_I;
               Expect (')');
               if N < 0 or (T = 160 and N > 3) or (T = kSTRIG and N > 7)
                 or (T = kEXTERR and N > 3)
               then
                  Err (5);
               end if;
               Fix_I (0);
            end;
         when 131 .. 134 | 136 .. 158 | 162 .. 164 | 205 .. 210 =>
            Numeric_Func (T);
         when others =>
            Syn_Err;
      end case;
   end Eval_Func;

   --  Fonctions à un seul paramètre
   procedure Numeric_Func (T : Integer) is
      X  : Long_Float;
      Ig : Boolean;
   begin
      Expect ('(');
      if T in 162 .. 164 then
         Ig := Accept_Ch ('#');
      end if;
      Evaluate;
      Expect (')');
      if T = kLEN or T = kVAL or T = 148 or T in 205 .. 207 then
         if VT /= '$' then
            Err (13);
         end if;
      elsif T /= kFRE and VT = '$' then
         Err (13);
      end if;
      X := (if VT = '$' then 0.0 else VN);
      case T is
         when 131 => Fix_I (if X > 0.0 then 1 elsif X < 0.0 then -1 else 0);  --  SGN
         when 132 => Fix (Floor (X), VT);                                     --  INT
         when 133 => Fix (abs X, VT);                                         --  ABS
         when 134 =>
            if X < 0.0 then
               Err (5);
            end if;
            Fix (Math.Sqrt (X), '!');
         when 136 => Fix (Math.Sin (X), '!');
         when 137 =>
            if X <= 0.0 then
               Err (5);
            end if;
            Fix (Math.Log (X), '!');
         when 138 =>
            if X > 88.02969 then
               Soft_Err (6);
               Fix (Max_Num, '!');
            else
               Fix (Math.Exp (X), '!');
            end if;
         when 139 => Fix (Math.Cos (X), '!');
         when 140 =>
            Fix ((if Math.Cos (X) = 0.0 then Max_Num else Math.Sin (X) / Math.Cos (X)),
                 '!');
         when 141 => Fix (Math.Arctan (X), '!');
         when kFRE => Fix (60000.0, '!');
         when 143 => Fix_I (255);                                             --  INP
         when 144 => Fix_I (Long_Long_Integer ((if Graph_Text then G_Col else Scr_Col) + 1));
         when kLEN => Fix_I (Long_Long_Integer (Length (VS)));
         when 146 => Set_V_Str (Num_To_Str (X, VT));
         when kVAL =>
            declare
               P  : Natural := 0;
               Ok : Boolean;
               V  : Long_Float;
               K  : Character;
            begin
               Scan_Num (-VS, P, True, Ok, V, K);
               if Ok then
                  Fix (V, K);
               else
                  Fix (0.0, '!');
               end if;
            end;
         when 148 =>                                                          --  ASC
            if Length (VS) = 0 then
               Err (5);
            end if;
            Fix_I (Long_Long_Integer (Character'Pos (Element (VS, 1))));
         when 149 => Set_V_Str ((1 => Character'Val (To_Byte)));              --  CHR$
         when 150 => Fix_I (Long_Long_Integer (Peek_B (Word (X))));
         when 151 => Set_V_Str (Rep (' ', To_Byte));
         when 152 | kHEX =>
            declare
               L : Long_Long_Integer := Round_I (X);
            begin
               if L < -32768 or L > 65535 then
                  Err (6);
               end if;
               if L < 0 then
                  L := L + 65536;
               end if;
               Set_V_Str (Num_Base (L, (if T = kHEX then 16 else 8)));
            end;
         when 154 => Fix_I (Long_Long_Integer (LP_Col + 1));
         when 155 => Fix_I (Long_Long_Integer (C_Int (X)));
         when 156 => Fix (X, '!');
         when 157 => Fix (X, '#');
         when 158 => Fix (Long_Float'Truncation (X), VT);
         when 162 =>                                                          --  EOF
            declare
               N : constant Positive := Check_File (To_Int, ' ');
            begin
               if Files (N).Mode = 'I' then
                  Fix_I (if F_Eof (N) then -1 else 0);
               elsif Files (N).Mode = 'R' then
                  Fix_I (if Files (N).Eof then -1 else 0);
               else
                  Fix_I (0);
               end if;
            end;
         when 163 | 164 =>                                             --  LOC et LOF
            declare
               N : constant Positive := Check_File (To_Int, ' ');
            begin
               if T = 164 then
                  Fix (File_Length (N), '!');
               elsif Files (N).Mode = 'R' then
                  Fix (Long_Float (Files (N).Rec), '!');
               else
                  Fix (Long_Float (Files (N).Cnt / 128), '!');
               end if;
            end;
         when 205 =>                                                          --  CVI
            if Length (VS) < 2 then
               Err (5);
            end if;
            declare
               V : constant Integer :=
                 Character'Pos (Element (VS, 1)) + 256 * Character'Pos (Element (VS, 2));
            begin
               Fix_I (Long_Long_Integer (if V > 32767 then V - 65536 else V));
            end;
         when 206 =>
            if Length (VS) < 4 then
               Err (5);
            end if;
            Fix (MBF_To_Num (-VS, 3), '!');
         when 207 =>
            if Length (VS) < 8 then
               Err (5);
            end if;
            Fix (MBF_To_Num (-VS, 7), '#');
         when kMKI =>
            declare
               N : constant Integer := To_Int mod 65536;
            begin
               Set_V_Str (Character'Val (N mod 256) & Character'Val (N / 256));
            end;
         when 209 => Set_V_Str (Num_To_MBF (X, 3));
         when 210 => Set_V_Str (Num_To_MBF (X, 7));
         when others => Syn_Err;
      end case;
   end Numeric_Func;

   ----------------------------------------------------------------------------
   --  Sauts
   ----------------------------------------------------------------------------

   procedure Goto_Idx (I : Natural) is
   begin
      if I < 1 or I > Line_Count then
         Err (8);
      end if;
      Load_Line (I);
      C_Pos := 0;
      Jumped := True;
      if Tron then
         Out_S ("[" & Img (Long_Long_Integer (Num_Of (I))) & "]");
      end if;
   end Goto_Idx;

   procedure Jump_To (N : Integer) is
      Found : Boolean;
      I     : Positive;
   begin
      Find_Line (N, Found, I);
      if not Found then
         Err (8);
      end if;
      Goto_Idx (I);
   end Jump_To;

   procedure Do_Break (P : Natural) is
   begin
      if Cur_Ptr > 0 and Cur_Ptr <= Line_Count then
         Screen_Msg (Msg_Break & Msg_At_Line & Img (Long_Long_Integer (Num_Of (Cur_Ptr))));
         Cont_Ok := True;
         Cont_Ptr := Cur_Ptr;
         Cont_Pos := P;
         Cont_Jump := True;
      else
         Screen_Msg (Msg_Break);
      end if;
      Stop_Exec := True;
   end Do_Break;

   ----------------------------------------------------------------------------
   --  PRINT, PRINT USING et WRITE
   ----------------------------------------------------------------------------

   --  Un champ numérique de PRINT USING : B chiffres avant le point, A après
   function Fmt_Num (Value : Long_Float; B, A : Integer; Fl : Unsigned_32) return String is
      function Has (M : Unsigned_32) return Boolean is ((Fl and M) /= 0);
      Neg : constant Boolean := Value < 0.0;
      X   : Long_Float := abs Value;
      I   : constant Integer := Integer'Max (0, A);
      W   : Integer := B + A + 1 + (if Has (2) then 1 else 0) + (if Has (97) then 1 else 0);
      E, DG : Integer := 0;
      S   : US;
      D   : US;
      M   : Long_Float;
   begin
      if Has (16) then
         W := W + 4;
         DG := B;
         if not Has (97) then
            DG := DG - 1;
         end if;
         if X /= 0.0 then
            E := Integer (Long_Float'Truncation (Math.Log (X) / Math.Log (10.0))) - DG + 1;
            M := X / 10.0 ** E;
            while M >= 10.0 ** DG loop
               M := M / 10.0;
               E := E + 1;
            end loop;
            while M < 10.0 ** (DG - 1) and DG > 0 loop
               M := M * 10.0;
               E := E - 1;
            end loop;
            M := Floor (M * 10.0 ** I + 0.5) / 10.0 ** I;
            if M >= 10.0 ** DG then
               M := M / 10.0;
               E := E + 1;
            end if;
            X := M;
         end if;
      end if;
      S := +Fixed_Str (X, Integer'Min (50, I));
      if A < 0 and then Index (S, ".") > 0 then
         S := +Slice (S, 1, Index (S, ".") - 1);
      end if;
      if (B = 0 or (Has (16) and DG = 0)) and then Length (S) >= 2
        and then Slice (S, 1, 2) = "0."
      then
         Delete (S, 1, 1);
      end if;
      if Has (8) then
         declare
            P : Integer := Index (S, ".");
         begin
            if P = 0 then
               P := Length (S) + 1;
            end if;
            P := P - 3;
            while P > 1 loop
               Insert (S, P, ",");
               P := P - 3;
            end loop;
         end;
      end if;
      if Has (16) then
         Append (S, "E" & (if E < 0 then "-" else "+") & Img2 (abs E));
      end if;
      if Has (2) then
         Insert (S, 1, "$");
      end if;
      if Neg then
         D := +"-";
      elsif Has (33) then
         D := +"+";
      elsif Has (64) then
         D := +" ";
      end if;
      S := (if Has (96) then S & D else D & S);
      if Length (S) > W then
         return "%" & (-S);
      end if;
      return Rep ((if Has (4) then '*' else ' '), W - Length (S)) & (-S);
   end Fmt_Num;

   procedure Do_Using is
      F : constant String := Eval_S;
      L : constant Natural := F'Length;
      Q : Natural := 0;
      P : Natural := 0;
      Any, No_NL : Boolean := False;

      function Ch (J : Natural) return Character is (At0 (F, J));

      --  Indique si un champ de format commence à la position J
      function Field_At (J : Natural) return Boolean is
         C : constant Character := Ch (J);
         N : constant Character := Ch (J + 1);
      begin
         case C is
            when '!' | '&' | '#' =>
               return True;
            when '\' =>
               Q := J + 1;
               while Ch (Q) = ' ' loop
                  Q := Q + 1;
               end loop;
               return Ch (Q) = '\';
            when '.' => return N = '#';
            when '+' => return N = '#' or N = '.' or N = '$' or N = '*';
            when '$' => return N = '$';
            when '*' => return N = '*';
            when others => return False;
         end case;
      end Field_At;

      --  Affiche le texte littéral jusqu'au champ suivant
      procedure Literal (Wrap : Boolean) is
      begin
         loop
            if P >= L then
               exit when not Wrap;
               P := 0;
            end if;
            exit when Field_At (P);
            if Ch (P) = '_' and P + 1 < L then
               P := P + 1;
            end if;
            Out_S ((1 => Ch (P)));
            P := P + 1;
         end loop;
      end Literal;

      C  : Character;
      Fl : Unsigned_32;
      B, A : Integer;
   begin
      if not (Accept_Ch (';') or else Accept_Ch (',')) then
         Syn_Err;
      end if;
      for J in 0 .. L - 1 loop
         if Field_At (J) then
            Any := True;
         end if;
      end loop;
      if not Any then
         Err (5);
      end if;
      loop
         Literal (True);
         Evaluate;
         C := Ch (P);
         if C = '!' or C = '&' or C = '\' then
            if VT /= '$' then
               Err (13);
            end if;
            if C = '!' then
               Out_S (Sub (-VS & " ", 0, 1));
               P := P + 1;
            elsif C = '&' then
               Out_S (-VS);
               P := P + 1;
            elsif Field_At (P) then
               B := Q - P + 1;
               Out_S (Sub (-VS & Rep (' ', B), 0, B));
               P := Q + 1;
            end if;
         else
            if VT = '$' then
               Err (13);
            end if;
            Fl := 0;
            B := 0;
            A := -1;
            if Ch (P) = '+' then
               Fl := 1;
               P := P + 1;
            end if;
            if Sub (F, P, 3) = "**$" then
               Fl := Fl or 6;
               B := 2;
               P := P + 3;
            elsif Sub (F, P, 2) = "**" then
               Fl := Fl or 4;
               B := 2;
               P := P + 2;
            elsif Sub (F, P, 2) = "$$" then
               Fl := Fl or 2;
               B := 1;
               P := P + 2;
            end if;
            while Ch (P) = '#' or Ch (P) = ',' loop
               if Ch (P) = ',' then
                  Fl := Fl or 8;
               end if;
               B := B + 1;
               P := P + 1;
            end loop;
            if Ch (P) = '.' then
               A := 0;
               P := P + 1;
               while Ch (P) = '#' loop
                  A := A + 1;
                  P := P + 1;
               end loop;
            end if;
            if Sub (F, P, 4) = "^^^^" then
               Fl := Fl or 16;
               P := P + 4;
            end if;
            if (Fl and 1) = 0 then
               if Ch (P) = '+' then
                  Fl := Fl or 32;
                  P := P + 1;
               elsif Ch (P) = '-' then
                  Fl := Fl or 64;
                  P := P + 1;
               end if;
            end if;
            Out_S (Fmt_Num (VN, B, A, Fl));
         end if;
         if Accept_Ch (';') or else Accept_Ch (',') then
            if End_Of_Stmt then
               No_NL := True;
               exit;
            end if;
         else
            if not End_Of_Stmt then
               Syn_Err;
            end if;
            Literal (False);
            exit;
         end if;
      end loop;
      if not No_NL then
         Out_Ln;
      end if;
   end Do_Using;

   --  Traite le « #n, » facultatif de PRINT et WRITE
   procedure File_Target is
   begin
      Out_F := Check_File (Eval_I, 'O');
      if not Accept_Ch (',') and then not End_Of_Stmt then
         Syn_Err;
      end if;
   end File_Target;

   procedure Do_Print (Dev : Integer) is
      No_NL : Boolean := False;
      W, P, N : Integer;
      C : Character;
   begin
      Out_F := Dev;
      if Dev = 0 and then Accept_Ch ('#') then
         File_Target;
      end if;
      if Accept_Tok (kUSING) then
         Do_Using;
         return;
      end if;
      W := Out_Width;
      while not End_Of_Stmt loop
         C := Next_Ch;
         No_NL := True;
         N := Tok_At (C_Pos);
         if C = ';' then
            C_Pos := C_Pos + 1;
         elsif C = ',' then
            C_Pos := C_Pos + 1;
            P := Out_Col;
            if W < 255 and P >= W - W mod 14 - 14 then
               Out_Ln;
            else
               Out_S (Rep (' ', 14 - P mod 14));
            end if;
         elsif N = kTAB or N = kSPC then
            Skip_Tok;
            P := Eval_I;
            Expect (')');
            P := Integer'Max (P, 0);
            if N = kTAB and P > 0 then
               P := P - 1;
            end if;
            if W < 255 then
               P := P mod W;
            end if;
            if N = kSPC then
               Out_S (Rep (' ', P));
            elsif P > Out_Col then
               Out_S (Rep (' ', P - Out_Col));
            elsif P < Out_Col then
               Out_Ln;
               Out_S (Rep (' ', P));
            end if;
         else
            No_NL := False;
            Evaluate;
            declare
               S : US;
            begin
               if VT = '$' then
                  S := VS;
               else
                  S := +Num_To_Str (VN, VT);
                  P := Out_Col + Length (S);
                  if Next_Ch /= ',' or else (W < 255 and then P >= W - W mod 14 - 14)
                    or else (P + 1) mod 14 /= 0
                  then
                     Append (S, ' ');
                  end if;
               end if;
               P := Out_Col;
               if W < 255 and P > 0 and P + Length (S) > W then
                  Out_Ln;
               end if;
               Out_S (-S);
            end;
         end if;
      end loop;
      if not No_NL then
         Out_Ln;
      end if;
   end Do_Print;

   procedure Do_Write is
   begin
      Out_F := 0;
      if Accept_Ch ('#') then
         File_Target;
      end if;
      while not End_Of_Stmt loop
         Evaluate;
         if VT = '$' then
            Out_S ('"' & (-VS) & '"');
         else
            Out_S (LT (Num_To_Str (VN, VT)));
         end if;
         exit when not (Accept_Ch (',') or else Accept_Ch (';'));
         Out_S (",");
      end loop;
      Out_Ln;
   end Do_Write;

   ----------------------------------------------------------------------------
   --  INPUT, LINE INPUT, DATA, READ et RESTORE
   ----------------------------------------------------------------------------

   procedure File_Input (Is_Line : Boolean) is
      N : constant Positive := Check_File (Eval_I, 'I');
   begin
      Expect (',');
      loop
         declare
            R  : constant Ref := Get_Var_Ref;
            S  : US;
            C  : Character;
            P  : Natural := 0;
            Ok : Boolean;
            V  : Long_Float;
            K  : Character;

            procedure Take is
            begin
               if Length (S) < 255 then
                  Append (S, C);
               end if;
               C := F_Get (N);
            end Take;
         begin
            if F_Eof (N) then
               Err (62);
            end if;
            C := F_Get (N);
            if Is_Line then
               while C /= CR_Ch and C /= LF_Ch and C /= EOF_Ch loop
                  Take;
               end loop;
            else
               while C = ' ' or C = CR_Ch or C = LF_Ch loop
                  C := F_Get (N);
               end loop;
               if C = EOF_Ch then
                  Err (62);
               end if;
               if C = '"' and R.T = '$' then
                  C := F_Get (N);
                  while C /= '"' and C /= EOF_Ch loop
                     Take;
                  end loop;
                  C := F_Get (N);
                  while C = ' ' loop
                     C := F_Get (N);
                  end loop;
               else
                  while C /= ',' and C /= CR_Ch and C /= LF_Ch and C /= EOF_Ch
                    and (R.T = '$' or C /= ' ')
                  loop
                     Take;
                  end loop;
                  if R.T = '$' then
                     S := +RT (-S);
                  else
                     while C = ' ' loop
                        C := F_Get (N);
                     end loop;
                  end if;
               end if;
               --  Le caractère lu en trop sera relu
               if C /= ',' and C /= CR_Ch and C /= LF_Ch and C /= EOF_Ch then
                  Files (N).Look := Character'Pos (C);
               end if;
            end if;
            if C = CR_Ch and then F_Peek (N) = LF_Ch then
               C := F_Get (N);
            end if;
            if R.T = '$' then
               Set_V_Str (-S);
            else
               Scan_Num (-S, P, True, Ok, V, K);
               if Ok then
                  Fix (V, K);
               else
                  Fix (0.0, '!');
               end if;
            end if;
            Store_Val (R);
         end;
         exit when Is_Line or else not Accept_Ch (',');
      end loop;
   end File_Input;

   procedure Do_Input (Is_Line : Boolean) is
      Prompt : US;
      Var_Pos : Natural;
      Ig : Boolean;
      Cancelled, Ok : Boolean;
   begin
      if Accept_Ch ('#') then
         File_Input (Is_Line);
         return;
      end if;
      Ig := Accept_Ch (';');
      if Next_Ch = '"' then
         Prompt := +Quoted;
         if Accept_Ch (';') then
            if not Is_Line then
               Append (Prompt, "? ");
            end if;
         elsif not Accept_Ch (',') then
            Syn_Err;
         end if;
      elsif not Is_Line then
         Prompt := +"? ";
      end if;
      Var_Pos := C_Pos;
      loop
         Out_F := 0;
         Out_S (-Prompt);
         declare
            Ln  : constant String := Edit_Line (Cancelled);
            Len : constant Natural := Ln'Length;
            P   : Natural;
         begin
            if Cancelled then
               Out_Ln;
               Do_Break (Stmt_Pos);
               return;
            end if;
            if Is_Line then
               declare
                  R : constant Ref := Get_Var_Ref;
               begin
                  Set_V_Str (Ln);
                  Store_Val (R);
               end;
               return;
            end if;
            --  Une première passe vérifie la saisie, la seconde range les valeurs
            Ok := True;
            for Pass in 0 .. 1 loop
               exit when not Ok;
               C_Pos := Var_Pos;
               P := 0;
               loop
                  declare
                     R     : constant Ref := Get_Var_Ref;
                     Start : Natural;
                     V     : Long_Float;
                     K     : Character;
                     Got   : Boolean;
                  begin
                     while At0 (Ln, P) = ' ' loop
                        P := P + 1;
                     end loop;
                     if R.T = '$' then
                        if At0 (Ln, P) = '"' then
                           P := P + 1;
                           Start := P;
                           while P < Len and then At0 (Ln, P) /= '"' loop
                              P := P + 1;
                           end loop;
                           Set_V_Str (Sub (Ln, Start, P - Start));
                           P := P + 1;
                           while At0 (Ln, P) = ' ' loop
                              P := P + 1;
                           end loop;
                        else
                           Start := P;
                           while P < Len and then At0 (Ln, P) /= ',' loop
                              P := P + 1;
                           end loop;
                           Set_V_Str (RT (Sub (Ln, Start, P - Start)));
                        end if;
                     else
                        VN := 0.0;
                        VT := '!';
                        if P < Len and then At0 (Ln, P) /= ',' then
                           begin
                              Scan_Num (Ln, P, True, Got, V, K);
                              Ok := Got;
                              VN := V;
                              VT := K;
                           exception
                              when GW_Error => Ok := False;
                           end;
                        end if;
                        while At0 (Ln, P) = ' ' loop
                           P := P + 1;
                        end loop;
                        if R.T = '%' and (VN < -32768.0 or VN > 32767.0) then
                           Ok := False;
                        end if;
                     end if;
                     exit when not Ok;
                     if Pass = 1 then
                        Store_Val (R);
                     end if;
                     if Accept_Ch (',') then
                        if At0 (Ln, P) = ',' then
                           P := P + 1;
                        else
                           Ok := False;
                        end if;
                     else
                        if P < Len then
                           Ok := False;
                        end if;
                        exit;
                     end if;
                  end;
                  exit when not Ok;
               end loop;
            end loop;
         end;
         exit when Ok;
         Out_S ("?Recommencez depuis le début");
         Out_Ln;
      end loop;
   end Do_Input;

   --  Lit la prochaine donnée d'un DATA ; faux s'il n'y en a plus
   function Next_Data (V : out US) return Boolean is
   begin
      V := Null_Unbounded_String;
      while Data_Ptr <= Line_Count loop
         declare
            Text : constant String := Text_Of (Data_Ptr);
            Len  : constant Natural := Text'Length;
            P    : Natural := Data_Pos;
            Q    : Natural;
            C    : Character;
            function Ch return Character is (At0 (Text, P));
         begin
            if not Data_In then
               while P < Len loop
                  C := Ch;
                  if C = '"' then
                     loop
                        P := P + 1;
                        exit when P >= Len or else Ch = '"';
                     end loop;
                     P := P + 1;
                  elsif C = ''' or C = Character'Val (16#80# + kREM) then
                     P := Len;
                  elsif C = Character'Val (16#80# + kDATA) then
                     Data_In := True;
                     P := P + 1;
                     exit;
                  else
                     P := P + (if C = FF_Tok then 2 else 1);
                  end if;
               end loop;
            end if;
            if not Data_In then
               Data_Ptr := Data_Ptr + 1;
               Data_Pos := 0;
            else
               while Ch = ' ' loop
                  P := P + 1;
               end loop;
               if Ch = '"' then
                  P := P + 1;
                  Q := P;
                  while P < Len and then Ch /= '"' loop
                     P := P + 1;
                  end loop;
                  V := +Sub (Text, Q, P - Q);
                  while P < Len and then Ch /= ',' and then Ch /= ':' loop
                     P := P + 1;
                  end loop;
               else
                  Q := P;
                  while P < Len and then Ch /= ',' and then Ch /= ':' loop
                     P := P + 1;
                  end loop;
                  V := +RT (Sub (Text, Q, P - Q));
               end if;
               if Ch = ',' then
                  P := P + 1;
               else
                  Data_In := False;
               end if;
               Data_Pos := P;
               Data_Line := Num_Of (Data_Ptr);
               return True;
            end if;
         end;
      end loop;
      return False;
   end Next_Data;

   procedure Do_Read is
      V  : US;
      P  : Natural;
      Ok : Boolean;
      X  : Long_Float;
      T  : Character;
   begin
      loop
         declare
            R : constant Ref := Get_Var_Ref;
         begin
            if not Next_Data (V) then
               Err (4);
            end if;
            if R.T = '$' then
               VS := V;
               VT := '$';
            else
               VN := 0.0;
               VT := '!';
               if Length (V) > 0 then
                  P := 0;
                  Scan_Num (-V, P, True, Ok, X, T);
                  if not Ok or P < Length (V) then
                     Force_Line := Data_Line;
                     Syn_Err;
                  end if;
                  VN := X;
                  VT := T;
               end if;
            end if;
            Store_Val (R);
         end;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Read;

   procedure Reset_Data is
   begin
      Data_Ptr := 1;
      Data_Pos := 0;
      Data_In := False;
   end Reset_Data;

   procedure Do_Restore is
      Found : Boolean;
      I     : Positive;
   begin
      Reset_Data;
      if Next_Is_Digit then
         Find_Line (Parse_Line_Num, Found, I);
         if not Found then
            Err (8);
         end if;
         Data_Ptr := I;
      end if;
   end Do_Restore;

   ----------------------------------------------------------------------------
   --  OPEN, CLOSE, FIELD, GET, PUT, LSET et RSET
   ----------------------------------------------------------------------------

   function Zeros (N : Natural) return US is
      R : US;
   begin
      for I in 1 .. N loop
         Append (R, NUL);
      end loop;
      return R;
   end Zeros;

   procedure Do_Open is
      Name : US := +Eval_S;
      M    : Character := ' ';
      RL   : Integer := 128;
      N    : Integer;
      Ig   : Boolean;
      H    : System.Address := Null_Address;
   begin
      if Accept_Tok (kFOR) then
         if Accept_Tok (kINPUT) then
            M := 'I';
         else
            declare
               W : constant String := Read_Word;
            begin
               if W = "OUTPUT" then
                  M := 'O';
               elsif W = "APPEND" then
                  M := 'A';
               elsif W = "RANDOM" then
                  M := 'R';
               else
                  Syn_Err;
               end if;
            end;
         end if;
         if Read_Word /= "AS" then
            Syn_Err;
         end if;
         Ig := Accept_Ch ('#');
         N := Eval_I;
         if Accept_Tok (kLEN) then
            Expect ('=');
            RL := Eval_I;
         end if;
      else
         if Length (Name) > 0 then
            M := Up (Element (Name, 1));
         end if;
         Expect (',');
         Ig := Accept_Ch ('#');
         N := Eval_I;
         Expect (',');
         Name := +Eval_S;
         if Accept_Ch (',') then
            RL := Eval_I;
         end if;
      end if;
      if N < 1 or N > Max_File then
         Err (52);
      end if;
      if Is_Open (N) then
         Err (55);
      end if;
      if RL < 1 or RL > 32767 then
         Err (5);
      end if;
      if M /= 'I' and M /= 'O' and M /= 'A' and M /= 'R' then
         Err (54);
      end if;
      if M = 'I' or M = 'R' then
         Name := +Find_File (-Name);
      end if;
      if Length (Name) > 0 and then not Is_Dir (-Name) then
         case M is
            when 'I' => H := C_Fopen (To_C (-Name), To_C ("rb"));
            when 'O' => H := C_Fopen (To_C (-Name), To_C ("wb"));
            when 'A' => H := C_Fopen (To_C (-Name), To_C ("ab"));
            when others =>
               H := C_Fopen (To_C (-Name), To_C ("r+b"));
               if H = Null_Address and then not Exists (-Name) then
                  H := C_Fopen (To_C (-Name), To_C ("w+b"));
               end if;
         end case;
      end if;
      if H = Null_Address then
         Err (IO_Error (-Name));
      end if;
      Files (N) := (H => H, Mode => M, Col => 0, Cnt => 0, Look => -1, Len => RL,
                    Buf => (if M = 'R' then Zeros (RL) else Null_Unbounded_String),
                    Rec => 0, Eof => False);
   end Do_Open;

   procedure Do_Close is
      N  : Integer;
      Ig : Boolean;
   begin
      if End_Of_Stmt then
         Close_All;
         return;
      end if;
      loop
         Ig := Accept_Ch ('#');
         N := Eval_I;
         if N < 1 or N > Max_File then
            Err (52);
         end if;
         Close_File (N);
         exit when not Accept_Ch (',');
      end loop;
   end Do_Close;

   procedure Sync_Fields (N : Positive) is
   begin
      for F of Fields loop
         if F.F = N then
            Set_Str (F.R, +Sub (-Files (N).Buf, F.Ofs, F.Len));
         end if;
      end loop;
   end Sync_Fields;

   procedure Do_Field is
      Ig : constant Boolean := Accept_Ch ('#');
      N  : constant Positive := Check_File (Eval_I, 'R');
      O  : Natural := 0;
      W  : Natural;
   begin
      while Accept_Ch (',') loop
         W := Eval_B;
         if Read_Word /= "AS" then
            Syn_Err;
         end if;
         declare
            R : constant Ref := Get_Var_Ref;
         begin
            if R.T /= '$' then
               Err (13);
            end if;
            if O + W > Files (N).Len then
               Err (50);
            end if;
            Drop_Fields (0, False, R);
            Fields.Append (Field_Rec'(F => N, Ofs => O, Len => W, R => R));
            O := O + W;
         end;
      end loop;
      Sync_Fields (N);
   end Do_Field;

   procedure Do_File_Get_Put (Is_Put : Boolean) is
      Ig  : constant Boolean := Accept_Ch ('#');
      N   : constant Positive := Check_File (Eval_I, 'R');
      Rec : Long_Float := Long_Float (Files (N).Rec + 1);
      OK  : Boolean;
      R   : int;
      pragma Unreferenced (R);
   begin
      if Accept_Ch (',') then
         Rec := Floor (Eval_N);
      end if;
      if Rec < 1.0 or Rec > 16777215.0 then
         Err (63);
      end if;
      R := C_Fseek (Files (N).H, long (Rec - 1.0) * long (Files (N).Len), 0);
      if Is_Put then
         F_Write (Files (N).H, -Files (N).Buf, OK);
         if not OK or C_Fflush (Files (N).H) /= 0 then
            Err (57);
         end if;
      else
         declare
            S   : String (1 .. Files (N).Len) := (others => NUL);
            Got : constant size_t :=
              C_Fread (S'Address, 1, S'Length, Files (N).H);
         begin
            Files (N).Eof := Integer (Got) < S'Length;
            Files (N).Buf := +S;
         end;
         Sync_Fields (N);
      end if;
      Files (N).Rec := Natural (Rec);
   end Do_File_Get_Put;

   procedure Do_LR_Set (Is_R : Boolean) is
      R : constant Ref := Get_Var_Ref;
      V : US;
      L : Natural;
      F_Idx : Integer := -1;
   begin
      if R.T /= '$' then
         Err (13);
      end if;
      Expect ('=');
      V := +Eval_S;
      for I in 0 .. Integer (Fields.Length) - 1 loop
         if Fields.Element (I).R = R then
            F_Idx := I;
         end if;
      end loop;
      L := (if F_Idx >= 0 then Fields.Element (F_Idx).Len else Length (Get_Str (R)));
      declare
         T : constant String := Sub (-V, 0, L);
         Pad : constant String (1 .. L - T'Length) := (others => ' ');
         S : constant String := (if Is_R then Pad & T else T & Pad);
      begin
         if F_Idx >= 0 and L > 0 then
            declare
               F : constant Field_Rec := Fields.Element (F_Idx);
            begin
               Replace_Slice (Files (F.F).Buf, F.Ofs + 1, F.Ofs + L, S);
            end;
         end if;
         Set_Str (R, +S);
      end;
   end Do_LR_Set;

   ----------------------------------------------------------------------------
   --  BSAVE, BLOAD, CALL, PALETTE et WAIT
   ----------------------------------------------------------------------------

   procedure Do_B_Save_Load (Is_Load : Boolean) is
      Name : US := +Eval_S;
      O, L : Integer := 0;
      Has_O : constant Boolean := Accept_Ch (',');
      Data : US;

      function LE (V : Integer) return String is
        (Character'Val (V mod 256) & Character'Val ((V / 256) mod 256));
      function Byte_At (I : Natural) return Integer is
        (Character'Pos (Element (Data, I + 1)));
   begin
      if Has_O then
         O := Word (Eval_N);
      end if;
      if not Is_Load then
         Expect (',');
         L := Word (Eval_N);
      end if;
      if Is_Load then
         Name := +Find_File (-Name);
         if not Read_Whole (-Name, Data) then
            Err (IO_Error (-Name));
         end if;
         if Length (Data) < 7 or else Byte_At (0) /= 16#FD# then
            Err (54);
         end if;
         if not Has_O then
            O := Byte_At (3) + 256 * Byte_At (4);
         end if;
         L := Integer'Min (Byte_At (5) + 256 * Byte_At (6), Length (Data) - 7);
         for I in 0 .. L - 1 loop
            Poke_B (O + I, Byte_At (7 + I));
         end loop;
      else
         Data := +(Character'Val (16#FD#) & LE (Def_Seg) & LE (O) & LE (L));
         for I in 0 .. L - 1 loop
            Append (Data, Character'Val (Peek_B (O + I)));
         end loop;
         if not Write_Whole (-Name, -Data) then
            Err (IO_Error (-Name));
         end if;
      end if;
   end Do_B_Save_Load;

   procedure Do_Call is
      R  : Ref;
   begin
      if not Is_Alpha (Next_Ch) then
         Syn_Err;
      end if;
      declare
         K : constant String := Read_Name;
      begin
         if Var_Names.Contains (K) and K (K'Last) = '$' then
            Err (13);
         end if;
      end;
      if Accept_Ch ('(') then
         loop
            R := Get_Var_Ref;
            exit when not Accept_Ch (',');
         end loop;
         Expect (')');
      end if;
      Err (5);      --  Pas de langage machine
   end Do_Call;

   --  Référence à un tableau (nom seul ou élément de départ)
   procedure Arr_Ref (S : out Store_Access; O : out Natural) is
      P : Natural;
   begin
      Skip_Sp;
      P := C_Pos;
      if not Is_Alpha (Cur) then
         Syn_Err;
      end if;
      O := 0;
      declare
         K : constant String := Read_Name;
      begin
         if Cur = '(' or Cur = '[' then
            C_Pos := P;
            declare
               R : constant Ref := Get_Var_Ref;
            begin
               O := R.Idx * Elem_Size (R.T);
            end;
         end if;
         if not Arr_Names.Contains (K) then
            Err (5);
         end if;
         S := Stores.Element (Arr_Names.Element (K));
      end;
   end Arr_Ref;

   procedure Set_Pal (A, C : Integer) is
   begin
      if In_Graph then
         Palette (G_Color (A) mod 16) := C;
         G_Dirty := True;
      end if;
   end Set_Pal;

   procedure Do_Palette is
      A, C : Integer;
   begin
      if End_Of_Stmt then
         Reset_Palette;
         G_Dirty := True;
         return;
      end if;
      if Accept_Tok (kUSING) then
         declare
            S : Store_Access;
            O : Natural;
         begin
            Arr_Ref (S, O);
            if S.T /= '%' then
               Err (13);
            end if;
            if O + 32 > S.Count * 2 then
               Err (5);
            end if;
            for I in 0 .. 15 loop
               C := Get_Int (S, O + I * 2);
               if C in 0 .. 63 then
                  Set_Pal (I, C);
               end if;
            end loop;
         end;
         return;
      end if;
      A := Eval_I;
      Expect (',');
      C := Eval_I;
      if A < 0 or A > 15 or C < -1 or C > 63 then
         Err (5);
      end if;
      if C >= 0 then
         Set_Pal (A, C);
      end if;
   end Do_Palette;

   procedure Do_Wait is
      X : Long_Float;
      B : Integer;
   begin
      X := Eval_N;
      Expect (',');
      B := Eval_B;
      if Accept_Ch (',') then
         B := Eval_B;
      end if;
   end Do_Wait;

   ----------------------------------------------------------------------------
   --  Affectations et déclarations
   ----------------------------------------------------------------------------

   procedure Do_Let is
      R : constant Ref := Get_Var_Ref;
   begin
      Expect ('=');
      Evaluate;
      Store_Val (R);
   end Do_Let;

   procedure Do_Mid_Stmt is
      R    : Ref;
      N    : Integer;
      M    : Integer := 255;
      S, V : US;
   begin
      Expect ('(');
      R := Get_Var_Ref;
      if R.T /= '$' then
         Err (13);
      end if;
      Expect (',');
      N := Eval_B;
      if Accept_Ch (',') then
         M := Eval_B;
      end if;
      Expect (')');
      Expect ('=');
      S := +Eval_S;
      V := Get_Str (R);
      if N = 0 or N > Length (V) then
         Err (5);
      end if;
      M := Integer'Min (M, Integer'Min (Length (S), Length (V) - N + 1));
      if M > 0 then
         Replace_Slice (V, N, N + M - 1, Slice (S, 1, M));
         Set_Str (R, V);
      end if;
   end Do_Mid_Stmt;

   --  Lit les indices d'un DIM dans D
   procedure Do_Dim is
   begin
      loop
         if not Is_Alpha (Next_Ch) then
            Syn_Err;
         end if;
         declare
            K   : constant String := Read_Name;
            D   : aliased Store;
            Sid : Natural;
         begin
            if not (Accept_Ch ('(') or else Accept_Ch ('[')) then
               Syn_Err;
            end if;
            loop
               if D.NDim >= Max_Dim then
                  Err (9);
               end if;
               D.NDim := D.NDim + 1;
               D.Dim (D.NDim) := Eval_I;
               exit when not Accept_Ch (',');
            end loop;
            if not (Accept_Ch (')') or else Accept_Ch (']')) then
               Syn_Err;
            end if;
            if Arr_Names.Contains (K) then
               Err (10);
            end if;
            Sid := Make_Arr (K, D'Unchecked_Access);
         end;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Dim;

   procedure Do_Erase is
   begin
      loop
         if not Is_Alpha (Next_Ch) then
            Syn_Err;
         end if;
         declare
            K : constant String := Read_Name;
         begin
            if Accept_Ch ('(') then
               Expect (')');
            end if;
            if not Arr_Names.Contains (K) then
               Err (5);
            end if;
            Drop_Arr (K);
         end;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Erase;

   procedure Do_Option is
      N : Integer;
   begin
      if Read_Word /= "BASE" then
         Syn_Err;
      end if;
      N := Parse_Line_Num;
      if N > 1 then
         Syn_Err;
      end if;
      if not Arr_Names.Is_Empty then
         Err (10);
      end if;
      Opt_Base := N;
   end Do_Option;

   procedure Do_Def is
      N : Integer := 0;
      X : Long_Float;
   begin
      if Accept_Tok (kFN) then
         if Cur_Ptr = 0 then
            Err (12);
         end if;
         if not Is_Alpha (Next_Ch) then
            Syn_Err;
         end if;
         declare
            K : constant String := Read_Name;
         begin
            if Fn_Names.Contains (K) then
               Fn_List.Replace_Element (Fn_Names.Element (K), Fn_Rec'(Cur_Ptr, C_Pos));
            else
               Fn_List.Append (Fn_Rec'(Cur_Ptr, C_Pos));
               Fn_Names.Insert (K, Fn_List.Last_Index);
            end if;
         end;
         Skip_Stmt;
      elsif Accept_Tok (kUSR) then
         if Is_Digit (Cur) then
            C_Pos := C_Pos + 1;
         end if;
         Expect ('=');
         X := Eval_N;
      else
         if Read_Word /= "SEG" then
            Syn_Err;
         end if;
         Def_Seg := N;
         if Accept_Ch ('=') then
            Def_Seg := Word (Eval_N);
         end if;
      end if;
   end Do_Def;

   procedure Do_Def_Type (T : Integer) is
      Types : constant String := "$%!#";
      D, E  : Character;
   begin
      loop
         D := Next_Ch;
         if not Is_Alpha (D) then
            Syn_Err;
         end if;
         C_Pos := C_Pos + 1;
         E := D;
         if Accept_Ch ('-') then
            E := Next_Ch;
            if not Is_Alpha (E) then
               Syn_Err;
            end if;
            C_Pos := C_Pos + 1;
         end if;
         for C in D .. E loop
            Def_T (C) := Types (T - kDEFSTR + 1);
         end loop;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Def_Type;

   procedure Do_Swap is
      A, B : Ref;
   begin
      A := Get_Var_Ref;
      Expect (',');
      B := Get_Var_Ref;
      if A.T /= B.T then
         Err (13);
      end if;
      if A.T = '$' then
         declare
            V : constant US := Get_Str (A);
         begin
            Set_Str (A, Get_Str (B));
            Set_Str (B, V);
         end;
      else
         declare
            V : constant Long_Float := Get_Num (A);
         begin
            Set_Num (A, Get_Num (B));
            Set_Num (B, V);
         end;
      end if;
   end Do_Swap;

   ----------------------------------------------------------------------------
   --  Boucles, sous-programmes et conditions
   ----------------------------------------------------------------------------

   --  Recherche du NEXT (ou WEND) correspondant, en sautant les blocs imbriqués
   function Scan_To (Opening, Closing : Integer) return Boolean is
      Depth : Natural := 0;
      C     : Character;
      T     : Integer;
   begin
      loop
         if C_Pos >= CL_Len then
            if Cur_Ptr = 0 or Cur_Ptr >= Line_Count then
               return False;
            end if;
            Load_Line (Cur_Ptr + 1);
            C_Pos := 0;
         else
            C := Cur;
            if C = '"' then
               Skip_String;
            elsif C = ''' then
               C_Pos := CL_Len;
            else
               T := Tok_At (C_Pos);
               if T > 0 then
                  Skip_Tok;
               else
                  C_Pos := C_Pos + 1;
               end if;
               if T = kREM then
                  C_Pos := CL_Len;
               elsif T = kDATA then
                  Skip_Data;
               elsif T = Opening then
                  Depth := Depth + 1;
               elsif T = Closing then
                  if Closing = kNEXT then
                     loop
                        if Is_Alpha (Next_Ch) then
                           while Is_Name (Cur) loop
                              C_Pos := C_Pos + 1;
                           end loop;
                           if Is_Type (Cur) then
                              C_Pos := C_Pos + 1;
                           end if;
                        end if;
                        if Depth = 0 then
                           return True;
                        end if;
                        Depth := Depth - 1;
                        exit when not Accept_Ch (',');
                     end loop;
                  else
                     if Depth = 0 then
                        return True;
                     end if;
                     Depth := Depth - 1;
                  end if;
               end if;
            end if;
         end if;
      end loop;
   end Scan_To;

   procedure Do_Next is
      I : Natural;
   begin
      loop
         I := For_SP;
         if I = 0 then
            Err (1);
         end if;
         if not End_Of_Stmt then
            declare
               R : constant Ref := Get_Var_Ref;
            begin
               while I > 0 and then For_Stk (I).R /= R loop
                  I := I - 1;
               end loop;
            end;
            if I = 0 then
               Err (1);
            end if;
         end if;
         For_SP := I;
         declare
            F : constant For_Rec := For_Stk (I);
            V : Long_Float;
         begin
            Store_Num (F.R, Get_Num (F.R) + F.Stp);
            V := Get_Num (F.R);
            if (F.Stp >= 0.0 and V <= F.Lim) or (F.Stp < 0.0 and V >= F.Lim) then
               Load_Line (F.LP);
               C_Pos := F.Pos;
               return;
            end if;
         end;
         For_SP := For_SP - 1;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Next;

   procedure Do_For is
      R : constant Ref := Get_Var_Ref;
      X, Lim, V : Long_Float;
      Stp : Long_Float := 1.0;
   begin
      if R.T = '$' then
         Err (13);
      end if;
      Expect ('=');
      X := Eval_N;
      Expect_Tok (kTO);
      Lim := Eval_N;
      if Accept_Tok (kSTEP) then
         Stp := Eval_N;
      end if;
      if not End_Of_Stmt then
         Syn_Err;
      end if;
      if R.T = '%' then
         Lim := Long_Float (C_Int (Lim));
         Stp := Long_Float (C_Int (Stp));
      elsif R.T = '!' then
         Lim := Sng (Lim);
         Stp := Sng (Stp);
      end if;
      Store_Num (R, X);
      for I in reverse 1 .. For_SP loop
         if For_Stk (I).R = R then
            For_SP := I - 1;
            exit;
         end if;
      end loop;
      if For_SP >= Max_For then
         Err (7);
      end if;
      For_SP := For_SP + 1;
      For_Stk (For_SP) := (R, Lim, Stp, Cur_Ptr, C_Pos);
      V := Get_Num (R);
      if (Stp >= 0.0 and V > Lim) or (Stp < 0.0 and V < Lim) then
         For_SP := For_SP - 1;
         if not Scan_To (kFOR, kNEXT) then
            Err (26);
         end if;
         if Accept_Ch (',') then
            Do_Next;
         end if;
      end if;
   end Do_For;

   procedure Do_While is
      P   : constant Natural := Stmt_Pos;
      V   : constant Long_Float := Eval_N;
      Top : constant Boolean :=
        While_SP > 0 and then While_Stk (While_SP).LP = Cur_Ptr
        and then While_Stk (While_SP).Pos = P;
   begin
      if V /= 0.0 then
         if not Top then
            if While_SP >= Max_While then
               Err (7);
            end if;
            While_SP := While_SP + 1;
            While_Stk (While_SP) := (Cur_Ptr, P);
         end if;
      else
         if Top then
            While_SP := While_SP - 1;
         end if;
         if not Scan_To (kWHILE, kWEND) then
            Err (29);
         end if;
      end if;
   end Do_While;

   procedure Do_Wend is
   begin
      if While_SP = 0 then
         Err (30);
      end if;
      Load_Line (While_Stk (While_SP).LP);
      C_Pos := While_Stk (While_SP).Pos;
      Jumped := True;
   end Do_Wend;

   procedure Push_Gosub (N : Integer) is
      Frame : Gosub_Rec;
   begin
      if Gosub_SP >= Max_Gosub then
         Err (7);
      end if;
      Frame := (Cur_Ptr, C_Pos, For_SP, While_SP, False, 0);
      Jump_To (N);
      Gosub_SP := Gosub_SP + 1;
      Gosub_Stk (Gosub_SP) := Frame;
   end Push_Gosub;

   procedure Do_Return is
      G : Gosub_Rec;
   begin
      if Gosub_SP = 0 then
         Err (3);
      end if;
      G := Gosub_Stk (Gosub_SP);
      Gosub_SP := Gosub_SP - 1;
      For_SP := Natural'Min (For_SP, G.For_SP);
      While_SP := Natural'Min (While_SP, G.While_SP);
      if G.Ev > 0 and then Ev_St (G.Ev) = 2 then
         Ev_St (G.Ev) := 1;
      end if;
      if Next_Is_Digit then
         Jump_To (Parse_Line_Num);
      else
         Load_Line (G.LP);
         C_Pos := G.Pos;
         Jumped := G.Jmp;
      end if;
   end Do_Return;

   --  Interception des événements : KEY(n), TIMER, COM(n), PEN, PLAY, STRIG(n)
   function Ev_Parse (T : Integer; Is_On : Boolean) return Ev_Index is
      X : Long_Float := 0.0;
      N : Long_Long_Integer;
   begin
      if T /= kPEN and (Is_On or (T /= kTIMER and T /= kPLAY)) then
         Expect ('(');
         X := Eval_N;
         Expect (')');
      end if;
      N := Round_I (X);
      case T is
         when kKEY =>
            if N < 1 or N > 20 then
               Err (5);
            end if;
            return Ev_Index (N);
         when kTIMER =>
            if Is_On then
               if X <= 0.0 or X > 86400.0 then
                  Err (5);
               end if;
               Timer_Int := X;
            end if;
            return 21;
         when kCOM =>
            if N < 1 or N > 2 then
               Err (5);
            end if;
            return Ev_Index (21 + N);
         when kPEN => return 24;
         when kPLAY => return 25;
         when others =>
            if N < 0 or N > 6 or N mod 2 /= 0 then
               Err (5);
            end if;
            return Ev_Index (26 + N / 2);
      end case;
   end Ev_Parse;

   procedure Do_Ev_Set (I : Ev_Index) is
   begin
      if Accept_Tok (kON) then
         Ev_St (I) := 1;
         if I = 21 then
            Timer_Ref := Secs;
         end if;
         if I <= 14 then
            Raw_Mode (True);
         end if;
      elsif Accept_Tok (kOFF) then
         Ev_St (I) := 0;
         Ev_Pend (I) := False;
      elsif Accept_Tok (kSTOP) then
         Ev_St (I) := 2;
      else
         Syn_Err;
      end if;
   end Do_Ev_Set;

   --  Déclenche un événement en attente : GOSUB implicite
   procedure Fire_Event is
      S     : Long_Float;
      Found : Boolean;
      J     : Positive;
   begin
      if Ev_St (21) = 1 then
         S := Secs - Timer_Ref;
         if S < 0.0 then
            S := S + 86400.0;
         end if;
         if S >= Timer_Int then
            Ev_Pend (21) := True;
            Timer_Ref := Secs;
         end if;
      end if;
      for I in Ev_Index loop
         if Ev_Pend (I) and Ev_St (I) = 1 and Ev_Line (I) /= 0 then
            Ev_Pend (I) := False;
            Find_Line (Ev_Line (I), Found, J);
            if Gosub_SP < Max_Gosub and Found then
               Gosub_SP := Gosub_SP + 1;
               Gosub_Stk (Gosub_SP) := (Cur_Ptr, C_Pos, For_SP, While_SP, True, I);
               Ev_St (I) := 2;
               Goto_Idx (J);
            end if;
            return;
         end if;
      end loop;
   end Fire_Event;

   procedure Do_On is
      T : constant Integer := Peek_Tok;
      N, K, Target, L : Integer;
      Is_Sub : Boolean := False;
   begin
      if T = kKEY or T = kTIMER or T = kCOM or T = kPEN or T = kPLAY or T = kSTRIG then
         Skip_Tok;
         N := Ev_Parse (T, True);
         Expect_Tok (kGOSUB);
         L := Parse_Line_Num;
         if L /= 0 and then not Line_Exists (L) then
            Err (8);
         end if;
         Ev_Line (N) := L;
         return;
      end if;
      if Accept_Tok (kERROR) then
         Expect_Tok (kGOTO);
         L := Parse_Line_Num;
         if L = 0 then
            On_Err_Line := 0;
            if In_Handler then
               Force_Line := Err_Lin;
               Err (Err_Num);
            end if;
         else
            if not Line_Exists (L) then
               Err (8);
            end if;
            On_Err_Line := L;
         end if;
         return;
      end if;
      N := Eval_I;
      if N < 0 or N > 255 then
         Err (5);
      end if;
      if Accept_Tok (kGOSUB) then
         Is_Sub := True;
      elsif not Accept_Tok (kGOTO) then
         Syn_Err;
      end if;
      K := 0;
      Target := 0;
      loop
         K := K + 1;
         L := Parse_Line_Num;
         if K = N then
            Target := L;
         end if;
         exit when not Accept_Ch (',');
      end loop;
      if N = 0 or N > K then
         return;
      end if;
      if Is_Sub then
         Push_Gosub (Target);
      else
         Jump_To (Target);
      end if;
   end Do_On;

   procedure Do_If is
      Cond, Is_Goto, Ig : Boolean;
      Depth : Natural := 0;
      C : Character;
      T : Integer;
   begin
      Evaluate;
      if VT = '$' then
         Err (13);
      end if;
      Cond := VN /= 0.0;
      Ig := Accept_Ch (',');
      Is_Goto := Accept_Tok (kGOTO);
      if not Is_Goto and then not Accept_Tok (kTHEN) then
         Syn_Err;
      end if;
      if not Cond then
         --  Recherche du ELSE correspondant en tenant compte des IF imbriqués
         Is_Goto := False;
         loop
            if C_Pos >= CL_Len then
               return;
            end if;
            C := Cur;
            if C = '"' then
               Skip_String;
            elsif C = ''' then
               C_Pos := CL_Len;
            else
               T := Tok_At (C_Pos);
               if T > 0 then
                  Skip_Tok;
               else
                  C_Pos := C_Pos + 1;
               end if;
               if T = kREM then
                  C_Pos := CL_Len;
               elsif T = kDATA then
                  Skip_Data;
               elsif T = kIF then
                  Depth := Depth + 1;
               elsif T = kELSE then
                  exit when Depth = 0;
                  Depth := Depth - 1;
               end if;
            end if;
         end loop;
      end if;
      if Next_Is_Digit then
         Jump_To (Parse_Line_Num);
      elsif Is_Goto then
         Syn_Err;
      else
         Jumped := True;
      end if;
   end Do_If;

   ----------------------------------------------------------------------------
   --  Programme : effacement, chargement, sauvegarde
   ----------------------------------------------------------------------------

   procedure Reset_Run is
   begin
      For_SP := 0;
      Gosub_SP := 0;
      While_SP := 0;
      Reset_Data;
   end Reset_Run;

   procedure Clear_Vars is
   begin
      Fields.Clear;
      for S of Stores loop
         Free_Store (S);
      end loop;
      Stores.Clear;
      Stores.Append (new Store);
      Var_Names.Clear;
      Arr_Names.Clear;
      Fn_List.Clear;
      Fn_Names.Clear;
      Var_Ptrs.Clear;
      Ptr_Keys.Clear;
   end Clear_Vars;

   procedure Clear_All is
   begin
      Clear_Vars;
      Def_T := (others => '!');
      Opt_Base := 0;
      Reset_Run;
      Rnd_X := 16#4FC752#;
      On_Err_Line := 0;
      In_Handler := False;
      Cont_Ok := False;
      Close_All;
      Ev_St := (others => 0);
      Ev_Pend := (others => False);
      Ev_Line := (others => 0);
      Common_Str := +",";
   end Clear_All;

   function Add_Ext (S : String) return String is
   begin
      for I in reverse S'Range loop
         exit when S (I) = '/' or S (I) = '\' or S (I) = ':';
         if S (I) = '.' then
            return S;
         end if;
      end loop;
      return S & ".BAS";
   end Add_Ext;

   --  Charge un programme enregistré en format binaire (en jetons)
   procedure Load_Binary (Data : String) is
      Pos  : Natural := 1;        --  Saute la signature FF
      Len  : constant Natural := Data'Length;
      Pend : Integer := -1;
      Eof  : Boolean := False;
      Signs : constant String := ">=<+-*/^";

      function RB return Integer is
         B : Integer;
      begin
         if Pend >= 0 then
            B := Pend;
            Pend := -1;
            return B;
         end if;
         if Pos >= Len then
            Eof := True;
            return 0;
         end if;
         B := Character'Pos (At0 (Data, Pos));
         Pos := Pos + 1;
         return B;
      end RB;

      function RW return Integer is
         Low : constant Integer := RB;
      begin
         return Low + 256 * RB;
      end RW;

      function Num (T : Character; K : Positive) return String is
         Buf : String (1 .. K);
      begin
         for I in Buf'Range loop
            Buf (I) := Character'Val (RB);
         end loop;
         declare
            X : constant Long_Float := MBF_To_Num (Buf, K - 1);
            S : constant String := LT (Num_To_Str (X, T));
            function Has (C : Character) return Boolean is
              (for some D of S => D = C);
         begin
            if T = '#' and not Has ('D') and S'Length <= 8 then
               return S & "#";
            elsif T = '!' and not Has ('.') and not Has ('E') and abs X <= 32767.0 then
               return S & "!";
            end if;
            return S;
         end;
      end Num;

      N, B, B2, B3, V : Integer;
      S : US;
      Lit, In_Q, Data_M : Boolean;

      procedure Add (Text : String) is
      begin
         Append (S, Text);
      end Add;
   begin
      loop
         exit when RW = 0;
         N := RW;
         S := Null_Unbounded_String;
         Lit := False;
         In_Q := False;
         Data_M := False;
         loop
            B := RB;
            exit when B = 0 or Eof;
            if Lit or (In_Q and B /= 16#22#) then
               Add ((1 => Character'Val (B)));
            elsif B = 16#22# then
               In_Q := not In_Q;
               Add ("""");
            elsif Data_M then
               Add ((1 => Character'Val (B)));
               if B = 16#3A# then
                  Data_M := False;
               end if;
            else
               case B is
                  when 16#0B# => Add ("&O" & Num_Base (Long_Long_Integer (RW), 8));
                  when 16#0C# => Add ("&H" & Num_Base (Long_Long_Integer (RW), 16));
                  when 16#0D# | 16#0E# => Add (Img (Long_Long_Integer (RW)));
                  when 16#0F# => Add (Img (Long_Long_Integer (RB)));
                  when 16#11# .. 16#1B# => Add (Img (Long_Long_Integer (B - 16#11#)));
                  when 16#1C# =>
                     V := RW;
                     Add (Img (Long_Long_Integer (if V > 32767 then V - 65536 else V)));
                  when 16#1D# => Add (Num ('!', 4));
                  when 16#1F# => Add (Num ('#', 8));
                  when 16#3A# =>
                     B2 := RB;
                     if B2 = 16#A1# then
                        Add (Tok_Str (kELSE));
                     elsif B2 = 16#8F# then
                        --  « :REM' » est la forme en jetons de l'apostrophe ;
                        --  un « :REM » ordinaire conserve son deux-points
                        B3 := RB;
                        if B3 = 16#D9# then
                           Add ("'");
                        else
                           Add (':' & Tok_Str (kREM));
                           Pend := B3;
                        end if;
                        Lit := True;
                     else
                        Add (":");
                        Pend := B2;
                     end if;
                  when 16#8F# =>
                     B2 := RB;
                     if B2 = 16#D9# then
                        Add ("'");
                     else
                        Add (Tok_Str (kREM));
                        Pend := B2;
                     end if;
                     Lit := True;
                  when 16#84# =>
                     Add (Tok_Str (kDATA));
                     Data_M := True;
                  when 16#E6# .. 16#ED# => Add ((1 => Signs (B - 16#E6# + 1)));
                  when 16#F4# => Add ("\");
                  when 16#D9# => Add ("'");
                  when 16#FD# .. 16#FF# =>
                     B2 := RB - 16#81# + (if B = 16#FD# then 205
                                          elsif B = 16#FE# then 165 else 128);
                     if B2 in 128 .. 215 then
                        Add (Tok_Str (B2));
                     end if;
                  when others => Add ((1 => Character'Val (B)));
               end case;
            end if;
         end loop;
         Store_Line (N, Sub (-S, 0, 255));
         exit when Eof;
      end loop;
   end Load_Binary;

   procedure Load_Program (File : String; Merge : Boolean) is
      Name : constant String := Add_Ext (File);
      Path : constant String := Find_File (Name);
      Data : US;
      First : Character;
   begin
      if not Read_Whole (Path, Data) then
         Err (IO_Error (Path));
      end if;
      First := (if Length (Data) = 0 then NUL else Element (Data, 1));
      if not Merge then
         Prog.Clear;
      end if;
      if First = FF_Tok then
         if Merge then
            Err (54);
         end if;
         Load_Binary (-Data);
      else
         if First = Character'Val (16#FE#) then
            Err (54);              --  Fichier protégé
         end if;
         declare
            All_Text : constant String := -Data;
            Last  : Natural := All_Text'Last;
            Start : Positive := All_Text'First;
            N, P  : Natural;

            procedure One_Line (Raw_Line : String) is
               S : constant String := LT (Sub (Raw_Line, 0, 255));
            begin
               if S = "" then
                  return;
               end if;
               if not Is_Digit (S (S'First)) then
                  Err (66);
               end if;
               N := 0;
               P := 0;
               while Is_Digit (At0 (S, P)) loop
                  if N < 1_000_000 then
                     N := N * 10 + Character'Pos (At0 (S, P)) - 48;
                  end if;
                  P := P + 1;
               end loop;
               if N > 65529 then
                  Syn_Err;
               end if;
               Store_Line (N, Crunch (LT (Sub (S, P))));
            end One_Line;
         begin
            for I in All_Text'Range loop
               if All_Text (I) = EOF_Ch then
                  Last := I - 1;
                  exit;
               end if;
            end loop;
            if Last >= 3 and then Sub (All_Text, 0, 3)
              = Character'Val (16#EF#) & Character'Val (16#BB#) & Character'Val (16#BF#)
            then
               Start := 4;
            end if;
            for I in Start .. Last + 1 loop
               if I > Last or else All_Text (I) = CR_Ch or else All_Text (I) = LF_Ch then
                  One_Line (All_Text (Start .. I - 1));
                  Start := I + 1;
               end if;
            end loop;
         end;
      end if;
      File_Name := +Name;
   end Load_Program;

   procedure Do_Save is
      Name : US := File_Name;
      Text : US;
   begin
      if not End_Of_Stmt and then Next_Ch /= ',' then
         Name := +Eval_S;
      end if;
      if Accept_Ch (',') then
         declare
            Option : constant String := Read_Word;
            pragma Unreferenced (Option);
         begin
            null;
         end;
      end if;
      if Length (Name) = 0 then
         Err (64);
      end if;
      Name := +Add_Ext (-Name);
      for L of Prog loop
         Append (Text, Img (Long_Long_Integer (L.Num)) & " " & Detok (-L.Text) & LF_Ch);
      end loop;
      if not Write_Whole (-Name, -Text) then
         Err (IO_Error (-Name));
      end if;
      File_Name := Name;
   end Do_Save;

   procedure Parse_Range (A, B : out Integer) is
   begin
      A := 0;
      B := 65535;
      if Next_Is_Digit then
         A := Parse_Line_Num;
         B := A;
         if Accept_Ch ('-') then
            B := 65535;
            if Next_Is_Digit then
               B := Parse_Line_Num;
            end if;
         end if;
      elsif Accept_Ch ('-') then
         B := Parse_Line_Num;
      end if;
   end Parse_Range;

   procedure Do_List (Dev : Integer) is
      A, B : Integer;
   begin
      Parse_Range (A, B);
      Out_F := Dev;
      for L of Prog loop
         if L.Num >= A and L.Num <= B then
            Out_S (Img (Long_Long_Integer (L.Num)) & " ");
            Out_S (Detok (-L.Text));
            Out_Ln;
            if Break_Requested then
               Break_Flag := False;
               exit;
            end if;
         end if;
      end loop;
      Out_F := 0;
      Stop_Exec := True;
   end Do_List;

   function Delete_Range (A, B : Integer) return Natural is
      Count : Natural := 0;
   begin
      for I in reverse 1 .. Line_Count loop
         if Num_Of (I) >= A and Num_Of (I) <= B then
            Prog.Delete (I);
            Count := Count + 1;
         end if;
      end loop;
      return Count;
   end Delete_Range;

   procedure Do_Delete is
      A, B : Integer;
   begin
      Parse_Range (A, B);
      if Delete_Range (A, B) = 0 then
         Err (5);
      end if;
      Clear_All;
      Stop_Exec := True;
   end Do_Delete;

   procedure Do_Renum is
      New_N : Integer := 10;
      Old   : Integer := 0;
      Step  : Integer := 10;
      Count : constant Natural := Line_Count;
      Found : Boolean;
      I0    : Positive;
      Texts : array (1 .. Count) of US;

      function Is_Ref (T : Integer) return Boolean is
        (T = kGOTO or T = kGOSUB or T = kTHEN or T = kELSE or T = kRESTORE
         or T = kRESUME or T = kRUN);
   begin
      if Next_Is_Digit then
         New_N := Parse_Line_Num;
      end if;
      if Accept_Ch (',') then
         if Next_Is_Digit then
            Old := Parse_Line_Num;
         end if;
         if Accept_Ch (',') then
            Step := Parse_Line_Num;
         end if;
      end if;
      Find_Line (Old, Found, I0);
      if Step = 0 or else (I0 > 1 and then I0 <= Count and then Num_Of (I0 - 1) >= New_N)
        or else Long_Long_Integer (New_N)
                + Long_Long_Integer (Count - I0) * Long_Long_Integer (Step) > 65529
      then
         Err (5);
      end if;
      for Li in 1 .. Count loop
         declare
            S : US := +Text_Of (Li);
            P : Natural := 0;
            T : Integer;
            Q, N : Natural;
            J : Positive;

            function Ch return Character is
              (if P < Length (S) then Element (S, P + 1) else NUL);
         begin
            while P < Length (S) loop
               if Ch = '"' then
                  loop
                     P := P + 1;
                     exit when P >= Length (S) or else Ch = '"';
                  end loop;
                  P := P + 1;
               else
                  exit when Ch = ''' or Ch = Character'Val (16#80# + kREM)
                    or Ch = Character'Val (16#80# + kDATA);
                  if Ch = FF_Tok then
                     T := (if P + 1 < Length (S)
                           then Character'Pos (Element (S, P + 2)) else 0);
                     P := P + 2;
                  else
                     T := Character'Pos (Ch) - 16#80#;
                     P := P + 1;
                  end if;
                  if Is_Ref (T) then
                     loop
                        while Ch = ' ' loop
                           P := P + 1;
                        end loop;
                        exit when not Is_Digit (Ch);
                        Q := P;
                        N := 0;
                        while Is_Digit (Ch) loop
                           if N < 1_000_000 then
                              N := N * 10 + Character'Pos (Ch) - 48;
                           end if;
                           P := P + 1;
                        end loop;
                        Find_Line (N, Found, J);
                        if N <= 65529 and Found then
                           if J >= I0 then
                              declare
                                 U : constant String :=
                                   Img (Long_Long_Integer (New_N + (J - I0) * Step));
                              begin
                                 Replace_Slice (S, Q + 1, P, U);
                                 P := Q + U'Length;
                              end;
                           end if;
                        else
                           Screen_Msg ("Ligne " & Img (Long_Long_Integer (N)) & " indéfinie"
                                       & Msg_At_Line & Img (Long_Long_Integer (Num_Of (Li))));
                        end if;
                        while Ch = ' ' loop
                           P := P + 1;
                        end loop;
                        exit when Ch /= ',';
                        P := P + 1;
                     end loop;
                  end if;
               end if;
            end loop;
            Texts (Li) := S;
         end;
      end loop;
      for Li in 1 .. Count loop
         Prog.Reference (Li).Text := Texts (Li);
      end loop;
      for Li in I0 .. Count loop
         Prog.Reference (Li).Num := New_N + (Li - I0) * Step;
      end loop;
      Clear_All;
      Stop_Exec := True;
   end Do_Renum;

   ----------------------------------------------------------------------------
   --  Commandes du système de fichiers
   ----------------------------------------------------------------------------

   --  Comparaison avec un masque contenant les jokers * et ?
   function Wild_Match (Mask, Name : String) return Boolean is
   begin
      if Mask = "" then
         return Name = "";
      elsif Mask (Mask'First) = '*' then
         return Wild_Match (Mask (Mask'First + 1 .. Mask'Last), Name)
           or else (Name /= ""
                    and then Wild_Match (Mask, Name (Name'First + 1 .. Name'Last)));
      elsif Name = "" then
         return False;
      elsif Mask (Mask'First) = '?' or else Up (Mask (Mask'First)) = Up (Name (Name'First))
      then
         return Wild_Match (Mask (Mask'First + 1 .. Mask'Last),
                            Name (Name'First + 1 .. Name'Last));
      end if;
      return False;
   end Wild_Match;

   --  Fichiers correspondant à un nom DOS avec jokers ; Dir reçoit le répertoire
   function Match_Files (Pattern : String; Dir : out US) return Name_Sets.Map is
      P : US := +Pattern;
      R : Name_Sets.Map;
   begin
      for I in 1 .. Length (P) loop
         if Element (P, I) = '\' then
            Replace_Element (P, I, '/');
         end if;
      end loop;
      if Is_Dir (-P) then
         if Element (P, Length (P)) /= '/' then
            Append (P, '/');
         end if;
         Append (P, '*');
      end if;
      Dir := +Dir_Part (-P);
      declare
         Base : constant String := Base_Part (-P);
         Mask : constant String := (if Base = "*.*" then "*" else Base);
      begin
         for C in List_Dir (-Dir).Iterate loop
            if Wild_Match (Mask, Name_Sets.Key (C)) then
               R.Include (Name_Sets.Key (C), Name_Sets.Element (C));
            end if;
         end loop;
      end;
      return R;
   end Match_Files;

   function Free_Space return String is
      B : aliased Stat_Vfs := (others => 0);
   begin
      if C_Statvfs (To_C ("."), B'Access) /= 0 then
         return "0";
      end if;
      return Img (Long_Long_Integer (B (1)) * Long_Long_Integer (B (4)));
   end Free_Space;

   procedure Do_Files is
      Pattern : US := +"*.*";
      Dir     : US;
      Found   : Name_Sets.Map;
   begin
      if not End_Of_Stmt then
         Pattern := +Eval_S;
      end if;
      Found := Match_Files (-Pattern, Dir);
      if Found.Is_Empty then
         Err (53);
      end if;
      Out_F := 0;
      Out_S (Dirs.Current_Directory);
      Out_Ln;
      for C in Found.Iterate loop
         declare
            Name : constant String := Name_Sets.Key (C);
            Dot  : constant Natural := Ada.Strings.Fixed.Index (Name, ".");
            I    : constant Integer := (if Dot = 0 then -1 else Dot - Name'First);
            N    : US := +Name;
         begin
            if I > 0 and I <= 8 and Name'Length - I - 1 <= 3 then
               N := +(Sub (Name, 0, I) & Rep (' ', 8 - I) & Sub (Name, I));
            elsif I < 0 and Name'Length <= 8 then
               N := +(Name & Rep (' ', 8 - Name'Length));
            end if;
            if Length (N) < 12 then
               Append (N, Rep (' ', 12 - Length (N)));
            end if;
            if Name_Sets.Element (C) then
               Append (N, "<DIR>");
            end if;
            if Length (N) < 18 then
               Append (N, Rep (' ', 18 - Length (N)));
            end if;
            Append (N, ' ');
            if Out_Col + Length (N) > Scr_W then
               Out_Ln;
            end if;
            Out_S (-N);
         end;
      end loop;
      if Out_Col > 0 then
         Out_Ln;
      end if;
      Out_S (Free_Space & " octets libres");
      Out_Ln;
   end Do_Files;

   procedure Do_Kill is
      Dir   : US;
      Found : constant Name_Sets.Map := Match_Files (Eval_S, Dir);
      Count : Natural := 0;
   begin
      for C in Found.Iterate loop
         if not Name_Sets.Element (C) then
            Count := Count + 1;
            begin
               Dirs.Delete_File ((-Dir) & Name_Sets.Key (C));
            exception
               when others => Err (70);
            end;
         end if;
      end loop;
      if Count = 0 then
         Err (53);
      end if;
   end Do_Kill;

   procedure Do_Name is
      Old, New_Name : US;
   begin
      Old := +Eval_S;
      if Read_Word /= "AS" then
         Syn_Err;
      end if;
      New_Name := +Eval_S;
      Old := +Find_File (-Old);
      if not Exists (-Old) then
         Err (53);
      end if;
      if Exists (-New_Name) then
         Err (58);
      end if;
      begin
         Dirs.Rename (-Old, -New_Name);
      exception
         when others => Err (IO_Error (-New_Name));
      end;
   end Do_Name;

   procedure Do_Dir (T : Integer) is
      D : constant String := Eval_S;
   begin
      if T = kCHDIR then
         Dirs.Set_Directory (D);
      elsif T = kMKDIR then
         Dirs.Create_Directory (D);
      else
         Dirs.Delete_Directory (D);
      end if;
   exception
      when GW_Error => raise;
      when others => Err (if T = kCHDIR then 76 else 75);
   end Do_Dir;

   procedure Do_Shell is
      C : US;
      R : int;
      pragma Unreferenced (R);
   begin
      if not End_Of_Stmt then
         C := +Eval_S;
      end if;
      Raw_Mode (False);
      Flush_Out;
      if Length (C) = 0 then
         C := +"/bin/sh";
      end if;
      Block_Sigint (False);
      R := C_System (To_C (-C));
      Block_Sigint (True);
   end Do_Shell;

   --  L'horloge du système n'est pas modifiée : la valeur est seulement vérifiée
   procedure Do_Set_Date_Time (T : Integer) is
      N : array (1 .. 3) of Integer := (others => 0);
      P : Natural := 0;
   begin
      Expect ('=');
      declare
         S : constant String := Eval_S;
      begin
         for I in N'Range loop
            while Is_Digit (At0 (S, P)) loop
               if N (I) < 100_000 then
                  N (I) := N (I) * 10 + Character'Pos (At0 (S, P)) - 48;
               end if;
               P := P + 1;
            end loop;
            if At0 (S, P) = '-' or At0 (S, P) = '/' or At0 (S, P) = ':' then
               P := P + 1;
            end if;
         end loop;
      end;
      if T = kDATE then
         if N (1) < 1 or N (1) > 12 or N (2) < 1 or N (2) > 31 then
            Err (5);
         end if;
      elsif N (1) > 23 or N (2) > 59 or N (3) > 59 then
         Err (5);
      end if;
   end Do_Set_Date_Time;

   procedure Do_Randomize is
      X  : Long_Float;
      P  : Natural;
      Ok, Cancelled : Boolean;
      T  : Character;
   begin
      if End_Of_Stmt then
         loop
            Out_F := 0;
            Out_S ("Germe du générateur aléatoire (-32768 à 32767)? ");
            declare
               S : constant String := Edit_Line (Cancelled);
            begin
               if Cancelled then
                  Out_Ln;
                  Do_Break (Stmt_Pos);
                  return;
               end if;
               P := 0;
               Scan_Num (S, P, True, Ok, X, T);
               Ok := Ok and LT (Sub (S, P)) = "";
            end;
            exit when Ok and X >= -32768.0 and X <= 32767.0;
         end loop;
      else
         X := Eval_N;
      end if;
      Rnd_X := (Rnd_X and 16#FF#)
        or Unsigned_64 (Round_I (X) mod 65536) * 256;
      X := Do_Rnd (1.0);
   end Do_Randomize;

   ----------------------------------------------------------------------------
   --  Écran et clavier
   ----------------------------------------------------------------------------

   procedure Clear_G_Text is
   begin
      G_Text := (others => (others => (NUL, 15)));
      G_Col := 0;
      G_Row := 0;
   end Clear_G_Text;

   procedure Do_Cls is
      N : Integer;
      X1, Y1, X2, Y2 : Integer;
   begin
      if not End_Of_Stmt then
         N := Eval_I;
      end if;
      if In_Graph then
         if View_On then
            View_Rect (X1, Y1, X2, Y2);
            Bar (0, 0, X2 - X1, Y2 - Y1, 0);
         else
            Pix.all := (others => 0);
         end if;
         Clear_G_Text;
         G_Dirty := True;
         Ansi ("2J");
         return;
      end if;
      Clear_Screen;
      if Key_Function then
         Show_Function_Key;
      end if;
   end Do_Cls;

   --  Séquence ANSI d'une couleur DOS
   function Ansi_Color (C, Base : Integer) return String is
      Map : constant array (0 .. 7) of Integer := (0, 4, 2, 6, 1, 5, 3, 7);
   begin
      return Img (Long_Long_Integer (Base + Map (C mod 8) + (if (C / 8) mod 2 = 1 then 60 else 0)));
   end Ansi_Color;

   function Has_Arg return Boolean is
   begin
      return not End_Of_Stmt and then Next_Ch /= ',';
   end Has_Arg;

   procedure Do_Color is
      F, B : Integer := -1;
      N : Integer;
   begin
      if Has_Arg then
         F := Eval_I;
      end if;
      if Accept_Ch (',') then
         if Has_Arg then
            B := Eval_I;
         end if;
         if Accept_Ch (',') then
            N := Eval_I;
         end if;
      end if;
      if F > 31 or B > 15 then
         Err (5);
      end if;
      if In_Graph then
         if G_Mode = 1 then
            if F >= 0 then
               G_Back := F mod 16;
            end if;
         else
            if F >= 0 then
               G_Fore := G_Color (F);
            end if;
            if B >= 0 then
               G_Back := B;
            end if;
         end if;
         G_Dirty := True;
         return;
      end if;
      if F >= 0 then
         Ansi ((if F > 15 then "5" else "25") & ";" & Ansi_Color (F mod 16, 30) & "m");
      end if;
      if B >= 0 then
         Ansi (Ansi_Color (B mod 8, 40) & "m");
      end if;
   end Do_Color;

   procedure Do_Locate is
      Graph : constant Boolean := Graph_Text;
      R : Integer := (if Graph then G_Row + 1 else Scr_Row);
      C : Integer := (if Graph then G_Col else Scr_Col) + 1;
      N : Integer;
   begin
      if Has_Arg then
         R := Eval_I;
      end if;
      if Accept_Ch (',') then
         if Has_Arg then
            C := Eval_I;
         end if;
         while Accept_Ch (',') loop
            if Has_Arg then
               N := Eval_I;
            end if;
         end loop;
      end if;
      if Graph then
         if R < 1 or R > 24 or C < 1 or C > Scr_W then
            Err (5);
         end if;
         G_Row := R - 1;
         G_Col := C - 1;
         return;
      end if;
      if R < V_Top or R > V_Bot or C < 1 or C > Scr_W then
         Err (5);
      end if;
      if TTY_Out then
         Ansi (Img (Long_Long_Integer (R)) & ";" & Img (Long_Long_Integer (C)) & "H");
      else
         --  Sortie redirigée : on approche la position avec des espaces
         if R /= Scr_Row or C - 1 < Scr_Col then
            Put_Out ((1 => LF_Ch));
            Scr_Col := 0;
         end if;
         Put_Out (Rep (' ', C - 1 - Scr_Col));
      end if;
      Scr_Row := R;
      Scr_Col := C - 1;
   end Do_Locate;

   procedure Do_Key is
      N : Integer;
      S : US;
   begin
      if Next_Ch = '(' then
         Do_Ev_Set (Ev_Parse (kKEY, False));
      elsif Accept_Tok (kON) then
         Key_Function := True;
         Show_Function_Key;
      elsif Accept_Tok (kOFF) then
         Key_Function := False;
         Show_Function_Key;
      elsif Accept_Tok (kLIST) then
         for I in Key_List'Range loop
            Out_S ("F" & Img (Long_Long_Integer (I)) & " " & Without_CR (-Key_List (I)));
            Out_Ln;
         end loop;
      else
         N := Eval_I;
         Expect (',');
         S := +Eval_S;
         if N < 1 or N > 10 then
            Err (5);
         end if;
         Key_List (N) := +Sub (-S, 0, 15);
         if Key_Function then
            Show_Function_Key;
         end if;
      end if;
   end Do_Key;

   procedure Do_Width is
      N, M : Integer;
   begin
      if Next_Ch = '"' or Next_Ch = '#' then
         Skip_Stmt;
         return;
      end if;
      N := Eval_I;
      if Accept_Ch (',') then
         M := Eval_I;
      end if;
      if N /= 40 and N /= 80 then
         Err (5);
      end if;
      Scr_W := N;
      V_Top := 1;
      V_Bot := 24;
      Clear_Screen;
   end Do_Width;

   ----------------------------------------------------------------------------
   --  Son (sans carte son : seules les durées sont respectées)
   ----------------------------------------------------------------------------

   procedure Sleep_Secs (S : Long_Float) is
      Left : Long_Float := S;
   begin
      Flush_Out;
      --  Par tranches, pour que Ctrl+C reste efficace
      while Left > 0.0 and not Break_Requested loop
         delay Duration (Long_Float'Min (Left, 0.1));
         Left := Left - 0.1;
      end loop;
   end Sleep_Secs;

   procedure Sound_Delay (Ms : Long_Float) is
   begin
      if TTY_Out and Ms > 0.0 then
         Sleep_Secs (Long_Float'Min (Ms, 3_600_000.0) / 1000.0);
      end if;
   end Sound_Delay;

   procedure Do_Sound is
      F, D : Long_Float;
   begin
      F := Eval_N;
      Expect (',');
      D := Eval_N;
      if (F < 37.0 and F /= 0.0) or F > 32767.0 or D < 0.0 or D > 65535.0 then
         Err (5);
      end if;
      Sound_Delay (D * 1000.0 / 18.2);
   end Do_Sound;

   procedure Play_Str (S : String; Depth : Natural) is
      Offsets : constant array (Character range 'A' .. 'G') of Integer :=
        (9, 11, 0, 2, 4, 5, 7);
      I : Natural := 0;
      Len : constant Natural := S'Length;
      C : Character;
      N, L : Integer;
      D : Long_Float;
      R : Ref;

      function Num (Def : Integer) return Integer is
         V : Integer := 0;
      begin
         while At0 (S, I) = ' ' loop
            I := I + 1;
         end loop;
         if At0 (S, I) = '=' then
            I := I + 1;
            return Sub_Num (S, I);
         end if;
         if not Is_Digit (At0 (S, I)) then
            return Def;
         end if;
         while Is_Digit (At0 (S, I)) loop
            if V < 1000 then
               V := V * 10 + Character'Pos (At0 (S, I)) - 48;
            end if;
            I := I + 1;
         end loop;
         return V;
      end Num;
   begin
      if Depth > 8 then
         Err (7);
      end if;
      while I < Len and not Break_Requested loop
         C := Up (At0 (S, I));
         I := I + 1;
         N := -2;
         L := 0;
         if C in 'A' .. 'G' then
            N := P_Oct * 12 + Offsets (C);
            if At0 (S, I) = '#' or At0 (S, I) = '+' then
               N := N + 1;
               I := I + 1;
            elsif At0 (S, I) = '-' then
               N := N - 1;
               I := I + 1;
            end if;
            L := Num (P_Len);
         else
            case C is
               when 'N' =>
                  N := Num (0) - 1;
                  L := P_Len;
               when 'P' | 'R' =>
                  N := -1;
                  L := Num (P_Len);
               when 'O' => P_Oct := Num (4) rem 7;
               when '>' =>
                  if P_Oct < 6 then
                     P_Oct := P_Oct + 1;
                  end if;
               when '<' =>
                  if P_Oct > 0 then
                     P_Oct := P_Oct - 1;
                  end if;
               when 'L' => P_Len := Num (4);
               when 'T' => P_Tempo := Num (120);
               when 'X' =>
                  if Sub_Ref (S, I, R) and then R.T = '$' then
                     Play_Str (-Get_Str (R), Depth + 1);
                  end if;
               when 'M' => I := I + 1;
               when others => null;
            end case;
         end if;
         if P_Len < 1 or P_Len > 64 or P_Tempo < 32 or P_Tempo > 255 then
            P_Len := 4;
            P_Tempo := 120;
            Err (5);
         end if;
         if N > -2 then
            if L < 1 or L > 64 then
               L := P_Len;
            end if;
            D := 240000.0 / Long_Float (P_Tempo * L);
            while At0 (S, I) = '.' loop
               D := D * 1.5;
               I := I + 1;
            end loop;
            Sound_Delay (D);
         end if;
      end loop;
   end Play_Str;

   ----------------------------------------------------------------------------
   --  Graphiques
   ----------------------------------------------------------------------------

   procedure Need_Graph is
   begin
      if not In_Graph then
         Err (5);
      end if;
   end Need_Graph;

   procedure Pair (A, B : out Long_Float) is
   begin
      Expect ('(');
      A := Eval_N;
      Expect (',');
      B := Eval_N;
      Expect (')');
   end Pair;

   procedure Parse_XY (X, Y : out Integer) is
      Rel : constant Boolean := Accept_Tok (kSTEP);
      A, B : Long_Float;
   begin
      Pair (A, B);
      if Rel then
         A := A + Un_X (GLX);
         B := B + Un_Y (GLY);
      end if;
      X := Map_X (A);
      Y := Map_Y (B);
   end Parse_XY;

   function Opt_Color return Integer is
   begin
      if Has_Arg then
         return G_Color (Eval_I);
      end if;
      return G_Fore;
   end Opt_Color;

   procedure Do_Screen is
      M : Integer := 0;
      N : Integer;
   begin
      if Next_Ch /= ',' then
         M := Eval_I;
      end if;
      while Accept_Ch (',') loop
         if Has_Arg then
            N := Eval_I;
         end if;
      end loop;
      if M = 0 then
         if In_Graph then
            Render_Graph;
            In_Graph := False;
            Scr_W := 80;
            V_Top := 1;
            V_Bot := 24;
            Clear_Screen;
            if Key_Function then
               Show_Function_Key;
            end if;
         end if;
         return;
      end if;
      if M /= 1 and M /= 2 and M /= 7 and M /= 8 and M /= 9 then
         Err (5);
      end if;
      if not In_Graph then
         Ansi ("2J");
      end if;
      In_Graph := True;
      View_On := False;
      Win_On := False;
      VOX := 0;
      VOY := 0;
      G_Mode := M;
      GW_W := (if M = 1 or M = 7 then 320 else 640);
      GW_H := (if M = 9 then 350 else 200);
      G_Fore := 15;
      if M = 1 then
         G_Fore := G_Color (3);
      end if;
      G_Back := 0;
      Scr_W := GW_W / 8;
      GLX := GW_W / 2;
      GLY := GW_H / 2;
      Pix.all := (others => 0);
      Clear_G_Text;
      Reset_Palette;
      G_Dirty := True;
   end Do_Screen;

   procedure Do_Pset (Is_Set : Boolean) is
      X, Y, C : Integer;
   begin
      Need_Graph;
      Parse_XY (X, Y);
      C := (if Is_Set then G_Fore else 0);
      if Accept_Ch (',') then
         C := G_Color (Eval_I);
      end if;
      Put_Pixel (SX (X), SY (Y), C);
      GLX := X;
      GLY := Y;
   end Do_Pset;

   procedure Do_Line is
      X1, Y1, X2, Y2, C : Integer;
      AX, AY, BX, BY : Integer;
      B : US;
   begin
      Need_Graph;
      X1 := GLX;
      Y1 := GLY;
      if Next_Ch /= '-' then
         Parse_XY (X1, Y1);
      end if;
      Expect ('-');
      GLX := X1;
      GLY := Y1;
      Parse_XY (X2, Y2);
      C := G_Fore;
      if Accept_Ch (',') then
         C := Opt_Color;
         if Accept_Ch (',') then
            B := +Read_Word;
         end if;
      end if;
      AX := SX (X1);
      AY := SY (Y1);
      BX := SX (X2);
      BY := SY (Y2);
      if B = "B" then
         Rectangle (AX, AY, BX, BY, C);
      elsif B = "BF" then
         Bar (Integer'Min (AX, BX), Integer'Min (AY, BY),
              Integer'Max (AX, BX), Integer'Max (AY, BY), C);
      else
         Draw_Line (AX, AY, BX, BY, C);
      end if;
      GLX := X2;
      GLY := Y2;
   end Do_Line;

   procedure Do_Circle is
      X, Y, C : Integer;
      R, A1, A2, Asp, RX, RY : Long_Float;
      function Degrees (A : Long_Float) return Integer is
        (Integer (Long_Float'Truncation
           ((A - 7.0 * Long_Float'Truncation (A / 7.0)) * 180.0 / Ada.Numerics.Pi + 0.5)));
   begin
      Need_Graph;
      Parse_XY (X, Y);
      Expect (',');
      R := Eval_N;
      C := G_Fore;
      A1 := 0.0;
      A2 := 2.0 * Ada.Numerics.Pi;
      Asp := 4.0 / 3.0 * Long_Float (GW_H) / Long_Float (GW_W);
      if Accept_Ch (',') then
         C := Opt_Color;
         if Accept_Ch (',') then
            if Next_Ch /= ',' then
               A1 := abs Eval_N;
            end if;
            if Accept_Ch (',') then
               if Next_Ch /= ',' then
                  A2 := abs Eval_N;
               end if;
               if Accept_Ch (',') then
                  Asp := Eval_N;
               end if;
            end if;
         end if;
      end if;
      if Win_On then
         R := R * Long_Float (V_Wid - 1) / abs (WX2 - WX1);
      end if;
      if Asp <= 0.0 then
         Asp := 1.0;
      end if;
      RX := R;
      RY := R * Asp;
      if Asp > 1.0 then
         RX := R / Asp;
         RY := R;
      end if;
      RX := Long_Float'Min (abs RX, 4000.0);
      RY := Long_Float'Min (abs RY, 4000.0);
      Ellipse (SX (X), SY (Y), Degrees (A1), Degrees (A2),
               Integer (Long_Float'Truncation (RX)),
               Integer (Long_Float'Truncation (RY)), C);
      GLX := X;
      GLY := Y;
   end Do_Circle;

   procedure Do_Paint is
      type Point is record
         X, Y : Integer;
      end record;
      package Point_Vectors is new Ada.Containers.Vectors (Natural, Point);
      X, Y, C, B, XL, XR, Max_X, Max_Y : Integer;
      A1, B1, A2, B2 : Integer;
      Stack : Point_Vectors.Vector;
      Run, F : Boolean;

      function Free (PX, PY : Integer) return Boolean is
         P : constant Integer := Get_Pixel (PX, PY);
      begin
         return P /= B and P /= C;
      end Free;
   begin
      Need_Graph;
      Parse_XY (X, Y);
      C := G_Fore;
      B := -1;
      if Accept_Ch (',') then
         C := Opt_Color;
         if Accept_Ch (',') then
            B := G_Color (Eval_I);
         end if;
      end if;
      if B < 0 then
         B := C;
      end if;
      View_Rect (A1, B1, A2, B2);
      Max_X := A2 - A1;
      Max_Y := B2 - B1;
      X := SX (X);
      Y := SY (Y);
      if X < 0 or Y < 0 or X > Max_X or Y > Max_Y then
         return;
      end if;
      Stack.Append (Point'(X, Y));
      while not Stack.Is_Empty loop
         X := Stack.Last_Element.X;
         Y := Stack.Last_Element.Y;
         Stack.Delete_Last;
         if Free (X, Y) then
            XL := X;
            XR := X;
            while XL > 0 and then Free (XL - 1, Y) loop
               XL := XL - 1;
            end loop;
            while XR < Max_X and then Free (XR + 1, Y) loop
               XR := XR + 1;
            end loop;
            Draw_Line (XL, Y, XR, Y, C);
            for K in 1 .. 2 loop
               declare
                  NY : constant Integer := (if K = 1 then Y - 1 else Y + 1);
               begin
                  if NY >= 0 and NY <= Max_Y then
                     Run := False;
                     for I in XL .. XR loop
                        F := Free (I, NY);
                        if F and not Run then
                           Stack.Append (Point'(I, NY));
                        end if;
                        Run := F;
                     end loop;
                  end if;
               end;
            end loop;
         end if;
      end loop;
   end Do_Paint;

   procedure Draw_Str (S : String; Depth : Natural) is
      I : Natural := 0;
      Len : constant Natural := S'Length;
      No_Draw, No_Move, Rel : Boolean := False;
      C : Character;
      X, Y, N, DX, DY : Integer;
      R : Ref;

      function Num (Def : Integer) return Integer is
         Neg : Boolean := False;
         V   : Integer;
      begin
         while At0 (S, I) = ' ' loop
            I := I + 1;
         end loop;
         if At0 (S, I) = '+' or At0 (S, I) = '-' then
            Neg := At0 (S, I) = '-';
            I := I + 1;
         end if;
         if At0 (S, I) = '=' then
            I := I + 1;
            V := Sub_Num (S, I);
         elsif Is_Digit (At0 (S, I)) then
            V := 0;
            while Is_Digit (At0 (S, I)) loop
               if V < 10000 then
                  V := V * 10 + Character'Pos (At0 (S, I)) - 48;
               end if;
               I := I + 1;
            end loop;
         else
            V := Def;
         end if;
         return (if Neg then -V else V);
      end Num;

      function Scaled (V : Integer) return Integer is
        (Integer (Long_Long_Integer (V) * Long_Long_Integer (Draw_Scale) / 4));
   begin
      if Depth > 8 then
         Err (7);
      end if;
      while I < Len loop
         C := Up (At0 (S, I));
         I := I + 1;
         DX := 0;
         DY := 0;
         case C is
            when 'B' => No_Draw := True;
            when 'N' => No_Move := True;
            when 'C' => G_Fore := G_Color (Num (15));
            when 'S' => Draw_Scale := Integer'Max (0, Integer'Min (255, Num (4)));
            when 'A' => N := Num (0);
            when 'X' =>
               if Sub_Ref (S, I, R) and then R.T = '$' then
                  Draw_Str (-Get_Str (R), Depth + 1);
               end if;
            when 'U' => DY := -1;
            when 'D' => DY := 1;
            when 'L' => DX := -1;
            when 'R' => DX := 1;
            when 'E' => DX := 1; DY := -1;
            when 'F' => DX := 1; DY := 1;
            when 'G' => DX := -1; DY := 1;
            when 'H' => DX := -1; DY := -1;
            when others => null;
         end case;
         if DX /= 0 or DY /= 0 or C = 'M' then
            if C = 'M' then
               while At0 (S, I) = ' ' loop
                  I := I + 1;
               end loop;
               Rel := At0 (S, I) = '+' or At0 (S, I) = '-';
               X := Num (if Rel then 0 else GLX);
               if Rel then
                  X := GLX + Scaled (X);
               end if;
               if At0 (S, I) = ',' then
                  I := I + 1;
               end if;
               Y := Num (if Rel then 0 else GLY);
               if Rel then
                  Y := GLY + Scaled (Y);
               end if;
            else
               N := Scaled (Num (1));
               X := GLX + DX * N;
               Y := GLY + DY * N;
            end if;
            X := Clip (Long_Float (X));
            Y := Clip (Long_Float (Y));
            if not No_Draw then
               Draw_Line (SX (GLX), SY (GLY), SX (X), SY (Y), G_Fore);
            end if;
            if not No_Move then
               GLX := X;
               GLY := Y;
            end if;
            No_Draw := False;
            No_Move := False;
         end if;
      end loop;
   end Draw_Str;

   --  GET et PUT graphiques, au format du GW-BASIC
   procedure Do_Graph_Get_Put (Is_Put : Boolean) is
      X1, Y1, X2, Y2 : Integer;
      A : Store_Access;
      O : Natural;
      Act : Integer := kXOR;
      B, Size, W, H, RB, Q, E, C, V, Mask : Integer;
      function Bits (I : Integer) return Unsigned_32 is (Unsigned_32 (I));
   begin
      Need_Graph;
      Parse_XY (X1, Y1);
      if not Is_Put then
         Expect ('-');
         Parse_XY (X2, Y2);
      end if;
      Expect (',');
      Arr_Ref (A, O);
      if Is_Put and then Accept_Ch (',') then
         Act := Peek_Tok;
         if Act = kPSET or Act = kPRESET or Act = kAND or Act = kOR or Act = kXOR then
            Skip_Tok;
         else
            Syn_Err;
         end if;
      end if;
      if A.T = '$' then
         Err (13);
      end if;
      B := (if G_Mode = 1 then 2 elsif G_Mode = 2 then 1 else 4);
      Size := A.Count * Elem_Size (A.T);
      if Is_Put then
         if O + 4 > Size then
            Err (5);
         end if;
         W := Get_Int (A, O) / B;
         H := Get_Int (A, O + 2);
         X2 := X1 + W - 1;
         Y2 := Y1 + H - 1;
      else
         if X1 > X2 then
            V := X1; X1 := X2; X2 := V;
         end if;
         if Y1 > Y2 then
            V := Y1; Y1 := Y2; Y2 := V;
         end if;
         W := X2 - X1 + 1;
         H := Y2 - Y1 + 1;
      end if;
      if W < 1 or H < 1 or W > 640 or H > 350 then
         Err (5);
      end if;
      RB := (W * B + 7) / 8;
      if 4 + RB * H > Size - O or X1 < 0 or Y1 < 0 or X2 >= GW_W or Y2 >= GW_H then
         Err (5);
      end if;
      if not Is_Put then
         Set_Byte (A, O, (W * B) mod 256);
         Set_Byte (A, O + 1, (W * B) / 256);
         Set_Byte (A, O + 2, H mod 256);
         Set_Byte (A, O + 3, H / 256);
         for I in 0 .. RB * H - 1 loop
            Set_Byte (A, O + 4 + I, 0);
         end loop;
      end if;
      Mask := 2 ** B - 1;
      for Y in 0 .. H - 1 loop
         for X in 0 .. W - 1 loop
            Q := O + 4 + Y * RB + X * B / 8;
            E := 8 - B - (X * B) mod 8;
            C := Log_Color (Get_Pixel (SX (X1 + X), SY (Y1 + Y)));
            if Is_Put then
               V := (Get_Byte (A, Q) / 2 ** E) mod (Mask + 1);
               if Act = kPSET then
                  C := V;
               elsif Act = kPRESET then
                  C := Mask - V;
               elsif Act = kAND then
                  C := Integer (Bits (C) and Bits (V));
               elsif Act = kOR then
                  C := Integer (Bits (C) or Bits (V));
               else
                  C := Integer (Bits (C) xor Bits (V));
               end if;
               Put_Pixel (SX (X1 + X), SY (Y1 + Y), G_Color (C));
            else
               Set_Byte (A, Q, Integer (Bits (Get_Byte (A, Q))
                                        or Bits ((C mod (Mask + 1)) * 2 ** E)));
            end if;
         end loop;
      end loop;
   end Do_Graph_Get_Put;

   --  VIEW [[SCREEN](x1,y1)-(x2,y2)[,[couleur][,bordure]]] et VIEW PRINT
   procedure Do_View is
      T : Integer := 1;
      B : Integer := 24;
      F : Integer := -1;
      Screen_Kw : Boolean;
      A1, B1, A2, B2 : Long_Float;
      X1, Y1, X2, Y2, V : Integer;
   begin
      if Accept_Tok (kPRINT) then
         if not End_Of_Stmt then
            T := Eval_I;
            Expect_Tok (kTO);
            B := Eval_I;
         end if;
         if T < 1 or B > 24 or T > B then
            Err (5);
         end if;
         V_Top := T;
         V_Bot := B;
         if not In_Graph then
            Ansi (Img (Long_Long_Integer (T)) & ";" & Img (Long_Long_Integer (B)) & "r");
            Ansi (Img (Long_Long_Integer (T)) & ";1H");
            Scr_Row := T;
            Scr_Col := 0;
         end if;
         return;
      end if;
      Need_Graph;
      View_On := False;
      VOX := 0;
      VOY := 0;
      if End_Of_Stmt then
         return;
      end if;
      Screen_Kw := Accept_Tok (kSCREEN);
      Pair (A1, B1);
      X1 := C_Int (A1);
      Y1 := C_Int (B1);
      Expect ('-');
      Pair (A2, B2);
      X2 := C_Int (A2);
      Y2 := C_Int (B2);
      B := -1;
      if Accept_Ch (',') then
         if Has_Arg then
            F := Eval_I;
         end if;
         if Accept_Ch (',') then
            B := Eval_I;
         end if;
      end if;
      if X1 > X2 then
         V := X1; X1 := X2; X2 := V;
      end if;
      if Y1 > Y2 then
         V := Y1; Y1 := Y2; Y2 := V;
      end if;
      if X1 < 0 or Y1 < 0 or X2 >= GW_W or Y2 >= GW_H then
         Err (5);
      end if;
      if B >= 0 then
         Rectangle (X1 - 1, Y1 - 1, X2 + 1, Y2 + 1, G_Color (B));
      end if;
      View_On := True;
      VX1 := X1;
      VY1 := Y1;
      VX2 := X2;
      VY2 := Y2;
      if F >= 0 then
         Bar (0, 0, X2 - X1, Y2 - Y1, G_Color (F));
      end if;
      if Screen_Kw then
         VOX := X1;
         VOY := Y1;
      end if;
      GLX := VOX + (X2 - X1) / 2;
      GLY := VOY + (Y2 - Y1) / 2;
   end Do_View;

   --  WINDOW [[SCREEN](x1,y1)-(x2,y2)]
   procedure Do_Window is
      X1, Y1, X2, Y2 : Long_Float;
   begin
      Need_Graph;
      Win_On := False;
      if End_Of_Stmt then
         return;
      end if;
      Win_Scr := Accept_Tok (kSCREEN);
      Pair (X1, Y1);
      Expect ('-');
      Pair (X2, Y2);
      if X1 = X2 or Y1 = Y2 then
         Err (5);
      end if;
      WX1 := Long_Float'Min (X1, X2);
      WX2 := Long_Float'Max (X1, X2);
      WY1 := Long_Float'Min (Y1, Y2);
      WY2 := Long_Float'Max (Y1, Y2);
      Win_On := True;
   end Do_Window;

   ----------------------------------------------------------------------------
   --  COMMON et CHAIN
   ----------------------------------------------------------------------------

   procedure Do_Common is
   begin
      loop
         if not Is_Alpha (Next_Ch) then
            Syn_Err;
         end if;
         declare
            K : US := +Read_Name;
         begin
            if Accept_Ch ('(') then
               Expect (')');
               Append (K, "()");
            end if;
            if Length (Common_Str) + Length (K) < 254 then
               Append (Common_Str, K & ",");
            end if;
         end;
         exit when not Accept_Ch (',');
      end loop;
   end Do_Common;

   --  Ne conserve que les variables nommées par COMMON
   procedure Keep_Common is
      Gone_Vars, Gone_Arrs : Name_Sets.Map;
   begin
      Fields.Clear;
      for C in Var_Names.Iterate loop
         if Index (Common_Str, "," & Name_Maps.Key (C) & ",") = 0 then
            Gone_Vars.Include (Name_Maps.Key (C), True);
         end if;
      end loop;
      for C in Arr_Names.Iterate loop
         if Index (Common_Str, "," & Name_Maps.Key (C) & "(),") = 0 then
            Gone_Arrs.Include (Name_Maps.Key (C), True);
         end if;
      end loop;
      for C in Gone_Vars.Iterate loop
         Var_Names.Delete (Name_Sets.Key (C));
      end loop;
      for C in Gone_Arrs.Iterate loop
         Drop_Arr (Name_Sets.Key (C));
      end loop;
   end Keep_Common;

   procedure Do_Chain is
      Merge : constant Boolean := Accept_Tok (kMERGE);
      Name  : constant String := Eval_S;
      L, I  : Integer;
      All_Vars, Del : Boolean := False;
      A, B : Integer := 0;
      Count : Natural;
   begin
      L := 0;
      I := -1;
      if Accept_Ch (',') then
         if Next_Is_Digit then
            L := Parse_Line_Num;
            I := 0;
         end if;
         if Accept_Ch (',') then
            if Peek_Tok /= kDELETE and Next_Ch /= ',' then
               All_Vars := Read_Word = "ALL";
            end if;
            if Accept_Ch (',') or else Peek_Tok = kDELETE then
               Expect_Tok (kDELETE);
               Parse_Range (A, B);
               Del := True;
            end if;
         end if;
      end if;
      if Del then
         Count := Delete_Range (A, B);
         I := (if L /= 0 then 0 else -1);
      end if;
      if not (All_Vars or Merge) then
         Keep_Common;
      end if;
      Common_Str := +",";
      Load_Program (Name, Merge);
      Fn_List.Clear;
      Fn_Names.Clear;
      Reset_Run;
      if Line_Count = 0 then
         Stop_Exec := True;
      elsif I >= 0 then
         Jump_To (L);
      else
         Goto_Idx (1);
      end if;
   end Do_Chain;

   procedure Help_Command is
   begin
      for W of KW loop
         if Length (W) > 0 then
            if Out_Col + 10 > Scr_W then
               Out_Ln;
            end if;
            Out_S (-W & Rep (' ', 10 - Length (W)));
         end if;
      end loop;
      Out_Ln;
   end Help_Command;

   ----------------------------------------------------------------------------
   --  Exécution d'une instruction
   ----------------------------------------------------------------------------

   procedure Exec_Statement is
      C : constant Character := Next_Ch;
      T, I, N : Integer;
      X : Long_Float;
      Found, Ig : Boolean;
      J : Positive;
   begin
      if C = NUL or C = ':' then
         return;
      elsif C = ''' then
         C_Pos := CL_Len;
         return;
      elsif Is_Alpha (C) then
         Do_Let;
         return;
      end if;
      T := Tok_At (C_Pos);
      if T = 0 then
         Syn_Err;
      end if;
      Skip_Tok;
      case T is
         when kEND =>
            Close_All;
            In_Handler := False;
            if Cur_Ptr > 0 then
               Cont_Ok := True;
               Cont_Ptr := Cur_Ptr;
               Cont_Pos := C_Pos;
               Cont_Jump := False;
            end if;
            Stop_Exec := True;
         when kFOR => Do_For;
         when kNEXT => Do_Next;
         when kDATA => Skip_Data;
         when kINPUT => Do_Input (False);
         when kDIM => Do_Dim;
         when kREAD => Do_Read;
         when kLET => Do_Let;
         when kGOTO => Jump_To (Parse_Line_Num);
         when kRUN =>
            I := -1;
            if Next_Ch = '"' then
               declare
                  Name : constant String := Eval_S;
               begin
                  if Accept_Ch (',') then
                     Ig := Read_Word = "R";
                  end if;
                  Load_Program (Name, False);
               end;
            elsif Next_Is_Digit then
               I := Parse_Line_Num;
            end if;
            Clear_All;
            if Line_Count = 0 then
               Stop_Exec := True;
            elsif I >= 0 then
               Jump_To (I);
            else
               Goto_Idx (1);
            end if;
         when kIF => Do_If;
         when kRESTORE => Do_Restore;
         when kGOSUB => Push_Gosub (Parse_Line_Num);
         when kRETURN => Do_Return;
         when kREM | kELSE => C_Pos := CL_Len;
         when kSTOP =>
            Do_Break (C_Pos);
            Cont_Jump := False;
         when kPRINT => Do_Print (0);
         when kLIST => Do_List (0);
         when kNEW =>
            Prog.Clear;
            Clear_All;
            Stop_Exec := True;
         when kON => Do_On;
         when kMOTOR | kLOCK | kUNLOCK | kLCOPY | kPCOPY => Skip_Stmt;
         when kDEF => Do_Def;
         when kPOKE | kOUT =>
            X := Eval_N;
            Expect (',');
            I := Eval_B;
            if T = kPOKE then
               Poke_B (Word (X), I);
            end if;
         when kCONT =>
            if not Cont_Ok then
               Err (17);
            end if;
            Load_Line (Cont_Ptr);
            C_Pos := Cont_Pos;
            Jumped := Cont_Jump;
            Cont_Ok := False;
         when kLPRINT => Do_Print (-1);
         when kLLIST => Do_List (-1);
         when kWIDTH => Do_Width;
         when kTRON => Tron := True;
         when kTROFF => Tron := False;
         when kSWAP => Do_Swap;
         when kERASE => Do_Erase;
         when kEDIT =>
            N := Parse_Line_Num;
            Find_Line (N, Found, J);
            if not Found then
               Err (8);
            end if;
            Edit_Buf := +(Img (Long_Long_Integer (N)) & " " & Detok (Text_Of (J)));
            Is_Edit := True;
            Stop_Exec := True;
         when kERROR =>
            I := Eval_I;
            if I < 1 or I > 255 then
               Err (5);
            end if;
            Err (I);
         when kRESUME =>
            if not In_Handler then
               Err (20);
            end if;
            In_Handler := False;
            if Accept_Tok (kNEXT) then
               Load_Line (Res_Ptr);
               C_Pos := Res_Pos;
               Skip_Stmt;
            else
               I := 0;
               if Next_Is_Digit then
                  I := Parse_Line_Num;
               end if;
               if I /= 0 then
                  Jump_To (I);
               else
                  Load_Line (Res_Ptr);
                  C_Pos := Res_Pos;
                  Jumped := True;
               end if;
            end if;
         when kDELETE => Do_Delete;
         when kAUTO =>
            Auto_Line := 10;
            Auto_Step := 10;
            if Next_Is_Digit then
               Auto_Line := Parse_Line_Num;
            end if;
            if Accept_Ch (',') and then Next_Is_Digit then
               Auto_Step := Parse_Line_Num;
            end if;
            Is_Auto := True;
            Stop_Exec := True;
         when kRENUM => Do_Renum;
         when kDEFSTR .. kDEFDBL => Do_Def_Type (T);
         when kLINE =>
            if Accept_Tok (kINPUT) then
               Do_Input (True);
            else
               Do_Line;
            end if;
         when kWHILE => Do_While;
         when kWEND => Do_Wend;
         when kWRITE => Do_Write;
         when kOPTION => Do_Option;
         when kRANDOMIZE => Do_Randomize;
         when kOPEN => Do_Open;
         when kCLOSE => Do_Close;
         when kLOAD =>
            declare
               Name : constant String := Eval_S;
               Run  : Boolean := False;
            begin
               if Accept_Ch (',') then
                  Run := Read_Word = "R";
               end if;
               if not Run then
                  Close_All;
               end if;
               Load_Program (Name, False);
               Clear_Vars;
               Reset_Run;
               On_Err_Line := 0;
               Cont_Ok := False;
               if Run and Line_Count > 0 then
                  Goto_Idx (1);
               else
                  Stop_Exec := True;
               end if;
            end;
         when kMERGE =>
            Load_Program (Eval_S, True);
            Stop_Exec := True;
         when kSAVE => Do_Save;
         when kCOLOR => Do_Color;
         when kCLS => Do_Cls;
         when kSOUND => Do_Sound;
         when kBEEP =>
            if TTY_Out then
               Put_Out ((1 => ASCII.BEL));
            end if;
            Sound_Delay (250.0);
         when kPSET | kPRESET => Do_Pset (T = kPSET);
         when kSCREEN => Do_Screen;
         when kKEY => Do_Key;
         when kLOCATE => Do_Locate;
         when kHELP => Help_Command;
         when kSLEEP =>
            X := 1.0;
            if not End_Of_Stmt then
               X := Eval_N;
            end if;
            Render_Graph;
            if X > 0.0 then
               Sleep_Secs (Long_Float'Min (X, 3600.0));
            end if;
         when kMID => Do_Mid_Stmt;
         when kFILES | kCAT => Do_Files;
         when kSYSTEM =>
            Terminated := True;
            Stop_Exec := True;
         when kNAME => Do_Name;
         when kKILL => Do_Kill;
         when kRESET => Close_All;
         when kCHAIN => Do_Chain;
         when kCOMMON => Do_Common;
         when kCLEAR | kCLR =>
            Skip_Stmt;
            Clear_All;
         when kFIELD => Do_Field;
         when kGET | kPUT =>
            if Next_Ch = '(' or else Peek_Tok = kSTEP then
               Do_Graph_Get_Put (T = kPUT);
            else
               Do_File_Get_Put (T = kPUT);
            end if;
         when kLSET | kRSET => Do_LR_Set (T = kRSET);
         when kBLOAD | kBSAVE => Do_B_Save_Load (T = kBLOAD);
         when kCALL | kCALLS => Do_Call;
         when kPALETTE => Do_Palette;
         when kWAIT => Do_Wait;
         when kVIEW => Do_View;
         when kWINDOW => Do_Window;
         when kTIMER | kCOM | kPEN | kSTRIG =>
            if T = kSTRIG and then Next_Ch /= '(' then
               if not (Accept_Tok (kON) or else Accept_Tok (kOFF)) then
                  Syn_Err;
               end if;
            else
               Do_Ev_Set (Ev_Parse (T, False));
            end if;
         when kENVIRON =>
            declare
               S : constant String := Eval_S;
               P : constant Natural := Ada.Strings.Fixed.Index (S, "=");
            begin
               if P <= S'First or Natural (Env_Map.Length) >= 64 then
                  Err (5);
               end if;
               Env_Map.Include (Upper (S (S'First .. P - 1)), S (P + 1 .. S'Last));
            end;
         when kIOCTL =>
            Ig := Accept_Ch ('#');
            N := Check_File (Eval_I, ' ');
            Expect (',');
            declare
               S : constant String := Eval_S;
               pragma Unreferenced (S);
            begin
               Err (5);
            end;
         when kDATE | kTIME => Do_Set_Date_Time (T);
         when kPAINT => Do_Paint;
         when kCIRCLE => Do_Circle;
         when kDRAW =>
            Need_Graph;
            Draw_Str (Eval_S, 0);
         when kPLAY =>
            N := Peek_Tok;
            if N = kON or N = kOFF or N = kSTOP then
               Do_Ev_Set (25);
            else
               Play_Str (Eval_S, 0);
            end if;
         when kCHDIR | kMKDIR | kRMDIR => Do_Dir (T);
         when kSHELL => Do_Shell;
         when others =>
            --  Mot réservé connu mais mal placé, ou instruction non disponible
            Err (if T in KW'Range and then Length (KW (T)) > 0 then 2 else 73);
      end case;
   end Exec_Statement;

   --  Interception par ON ERROR, sinon affichage. Retourne vrai pour continuer.
   function Handle_Error (Code : Integer) return Boolean is
      E, L  : Integer;
      Found : Boolean;
      I     : Positive;
   begin
      E := Code;
      if Force_Line >= 0 then
         L := Force_Line;
      elsif Stmt_Ptr > 0 and Stmt_Ptr <= Line_Count then
         L := Num_Of (Stmt_Ptr);
      else
         L := 65535;
      end if;
      Force_Line := -1;
      Err_Num := E;
      Err_Lin := L;
      Ev_Depth := 0;
      if On_Err_Line /= 0 and not In_Handler then
         In_Handler := True;
         Res_Ptr := Stmt_Ptr;
         Res_Pos := Stmt_Pos;
         begin
            Jump_To (On_Err_Line);
            return True;
         exception
            when GW_Error => E := Raised_Code;
         end;
      end if;
      In_Handler := False;
      Screen_Msg (Err_Text (E)
                  & (if L /= 65535 then Msg_At_Line & Img (Long_Long_Integer (L)) else ""));
      if E = 2 and L /= 65535 then
         Find_Line (L, Found, I);
         if Found then
            Edit_Buf := +(Img (Long_Long_Integer (L)) & " " & Detok (Text_Of (I)));
            Is_Edit := True;
         end if;
      end if;
      Cont_Ok := False;
      return False;
   end Handle_Error;

   ----------------------------------------------------------------------------
   --  Boucle d'exécution
   ----------------------------------------------------------------------------

   procedure Execute is
      use type Ada.Calendar.Time;
      C    : Character;
      Code : Integer;
   begin
      Stop_Exec := False;
      loop
         begin
            Poll_Cnt := Poll_Cnt + 1;
            if Poll_Cnt mod 16 = 0 then
               if Break_Requested then
                  null;            --  Traité plus bas
               end if;
               Poll_Key;
               if Cur_Ptr > 0 then
                  Fire_Event;
               end if;
               if Poll_Cnt mod 256 = 0 then
                  Flush_Out;
               end if;
               if In_Graph and then G_Dirty
                 and then Ada.Calendar.Clock - G_Last > 0.25
               then
                  Render_Graph;
               end if;
            end if;
            if Break_Flag then
               Break_Flag := False;
               Do_Break (C_Pos);
               return;
            end if;
            Stmt_Ptr := Cur_Ptr;
            Stmt_Pos := C_Pos;
            Ev_Depth := 0;
            Out_F := 0;
            Jumped := False;
            Exec_Statement;
            if Stop_Exec then
               return;
            end if;
            if not Jumped then
               C := Next_Ch;
               if C = ':' then
                  C_Pos := C_Pos + 1;
               elsif C = ''' or Tok_At (C_Pos) = kELSE then
                  C_Pos := CL_Len;
               elsif C /= NUL then
                  Syn_Err;
               end if;
            end if;
            if Next_Ch = NUL then
               if Cur_Ptr = 0 then
                  return;
               end if;
               if Cur_Ptr >= Line_Count then
                  if In_Handler then
                     Err (19);
                  end if;
                  Close_All;
                  return;
               end if;
               Goto_Idx (Cur_Ptr + 1);
            end if;
         exception
            when GW_Error | Constraint_Error | Ada.Numerics.Argument_Error =>
               --  Une erreur d'exécution Ada devient « Appel de fonction illégal »
               Code := Raised_Code;
               if Code = 0 then
                  Code := 5;
               end if;
               Raised_Code := 0;
               if not Handle_Error (Code) then
                  return;
               end if;
            when Storage_Error =>
               if not Handle_Error (7) then
                  return;
               end if;
            when GW_Exit =>
               raise;
            when others =>
               if not Handle_Error (5) then
                  return;
               end if;
         end;
         Raised_Code := 0;
      end loop;
   end Execute;

   --  Traitement d'une ligne tapée au clavier
   procedure Process_Line (Input : String) is
      S : constant String := LT (Input);
      P, N : Natural := 0;
   begin
      if S = "" then
         Show_Ok := False;
         return;
      end if;
      Raised_Code := 0;
      if Is_Digit (S (S'First)) then
         Show_Ok := False;
         while Is_Digit (At0 (S, P)) loop
            if N < 1_000_000 then
               N := N * 10 + Character'Pos (At0 (S, P)) - 48;
            end if;
            P := P + 1;
         end loop;
         if N > 65529 then
            Screen_Msg (Err_Text (2));
            Show_Ok := True;
            return;
         end if;
         if Is_Auto then
            if At0 (S, P) = '*' then
               P := P + 1;
            end if;
            Auto_Line := N + Auto_Step;
         end if;
         declare
            Rest : constant String := LT (Sub (S, P));
         begin
            if Rest = "" and then not Line_Exists (N) then
               Screen_Msg (Err_Text (8));
               Show_Ok := True;
               return;
            end if;
            begin
               Store_Line (N, Crunch (Rest));
            exception
               when GW_Error => Screen_Msg (Err_Text (Raised_Code));
            end;
         end;
         Clear_All;
      else
         Direct_Line := +Crunch (S);
         Load_Line (0);
         C_Pos := 0;
         Execute;
         Render_Graph;
         if Graph_Text and G_Col > 0 then
            G_New_Line;
         end if;
      end if;
   end Process_Line;

   procedure Run_Interpreter (File : String) is
      Cancelled : Boolean;
      Prefix    : US;
   begin
      --  Comme sous DOS : 24 lignes de travail et les touches de fonction
      if TTY_Out then
         Put_Out (ASCII.ESC & "[2J" & ASCII.ESC & "[1;24r");
         Key_Function := True;
         Show_Function_Key;
         Put_Out (ASCII.ESC & "[1;1H");
      end if;
      Scr_Write ("GW-BASIC Clone " & Version);
      New_Line_Scr;
      Scr_Write ("Licence libre et open source MIT 2021, 2022, 2024, 2026");
      New_Line_Scr;
      begin
         if File /= "" then
            File_Name := +File;
            Process_Line ("RUN """ & File & """");
         end if;
         while not Terminated loop
            if Show_Ok then
               Raw_Mode (False);
               Render_Graph;
               if not Graph_Text and Scr_Col > 0 then
                  New_Line_Scr;
               end if;
               Out_F := 0;
               Out_S ("Ok");
               Out_Ln;
            end if;
            Show_Ok := True;
            Prefix := Null_Unbounded_String;
            if Is_Edit then
               --  Sans éditeur plein écran : la ligne est affichée, puis retapée
               Scr_Write (-Edit_Buf);
               New_Line_Scr;
               Is_Edit := False;
            elsif Is_Auto then
               Prefix := +(Img (Long_Long_Integer (Auto_Line))
                           & (if Line_Exists (Auto_Line) then "*" else " "));
               Scr_Write (-Prefix);
            end if;
            declare
               Line : constant String := Edit_Line (Cancelled);
            begin
               if Cancelled then
                  New_Line_Scr;
                  Is_Auto := False;
                  Show_Ok := False;
               elsif Is_Auto and Length (Prefix) > 0 then
                  --  Une ligne vide termine la numérotation automatique
                  if Line = "" then
                     Is_Auto := False;
                  else
                     Process_Line ((-Prefix) & Line);
                  end if;
               else
                  Process_Line (Line);
               end if;
            end;
         end loop;
      exception
         when GW_Exit => null;    --  Fin de l'entrée
      end;
      Close_All;
      Render_Graph;
      Raw_Mode (False);
      if TTY_Out then
         Put_Out (ASCII.ESC & "[0m" & ASCII.ESC & "[r" & ASCII.ESC & "[2J"
                  & ASCII.ESC & "[H");
      end if;
      Flush_Out;
   end Run_Interpreter;

   First_Arg : constant String :=
     (if Ada.Command_Line.Argument_Count > 0 then Ada.Command_Line.Argument (1) else "");

begin
   Init_Keywords;
   if First_Arg = "/?" or First_Arg = "--help" or First_Arg = "-h" then
      Put_Out ("GWBASIC : Cette commande permet de lancer l'interpréteur de GWBASIC."
               & LF_Ch & LF_Ch & "Syntaxe : GWBASIC [fichier]" & LF_Ch & LF_Ch
               & " fichier   Ce paramètre permet d'indiquer le nom du fichier BASIC."
               & LF_Ch);
      Flush_Out;
      return;
   elsif First_Arg = "--version" then
      Put_Out ("GWBASIC " & Version & " - Clone Ada de corail, MS-DOS-0, GWBASIC-0"
               & LF_Ch & "Licence MIT" & LF_Ch & LF_Ch
               & "Écrit par Sylvain Maltais" & LF_Ch);
      Flush_Out;
      return;
   end if;
   Key_List := (+"LIST ", +("RUN" & CR_Ch), +"LOAD""", +"SAVE""", +("CONT" & CR_Ch),
                +",""LPT1", +("TRON" & CR_Ch), +("TROFF" & CR_Ch), +"KEY ", +"SCREEN");
   Reset_Palette;
   Clear_All;
   Block_Sigint (True);
   Run_Interpreter
     (if Ada.Command_Line.Argument_Count > 0
      then Ada.Command_Line.Argument (Ada.Command_Line.Argument_Count) else "");
end GWBasic;
