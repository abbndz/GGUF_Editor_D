unit uFpScaleMeta;

{ Niveau 3 NVFP4 : synthese du vecteur outer_scale par expert (amax/den),
  stocke EN MEMOIRE dans TGGUFTensorInfo. Aucun fichier intermediaire.
    - ST  : TryAttachFpScale (depuis les entrees _amax / _outer_scale_denominator)
    - GGUF: AttachFpScaleFromGGUF (depuis les tenseurs <name>.scale deja presents)
    - lecture valeurs : GetScaleValues (mem, transpose, ou fichier source)

uSafeTensors ──► DetectSafeView ──► NVFP4_ST / MXFP4_ST / MXFP8_ST (vue logique)
     │                                    │
     │  TryAttachOuterScaleFromSafe       │  (amax/den → .scale synthétique)
     ▼                                    ▼
  TGGUFTensorInfo ◄───────────────── OuterScaleTensor
     │
     ├──────── TTensorReader (lecture + dequant + sim)
     │              │
     │              ├─ Raw=True  → FSrcBuf + FSTScalesBlkBuf (octets bruts)
     │              └─ NoSim=True→ FF32 = valeur réelle × outer
     │
     ├──────── TFullDiffPipeline (passe FULL parallèle)
     │              │
     │              └─ DoDequant (copie locale de la logique ci-dessus)
     │
     └──────── uGGUFWriter.WriteView
                    ├─ exact  → ConvertNVFP4_ST_To_NVFP4_Bulk (repack octets)
                    └─ requant → Quant(R.F32Data → GGML block)


    }

interface

uses
  System.SysUtils, System.Classes ,
  System.Generics.Collections,          // <-- TDictionary + TIStringComparer
  System.StrUtils,                      // <-- EndsText (RTL)
  uGGUFModel, uGGMLConstants, uGGMLTypes, uSafeTensors, uLog, uStrUtils , uMath;

{$POINTERMATH ON}

{const
  SCALE_SUFFIX = '.scale';
  WEIGHT_SUFFIX = '.weight';
  AMAX_SUFFIX = '_weight_amax';  //AMAX_SUFFIX = '_weight_amax';  ou  '_amax';
  OUTERDEN_SUFFIX = '_weight_outer_scale_denominator'; //_weight_outer_scale_denominator    }
const
  // Denominateur canonique NVFP4 : 448 (UE4M3 max fini) * 6 (kvalue FP4 max) = 2688.
  // = ce qu'encode deja "outer_scale_denominator" dans les checkpoints torchao/NVIDIA.
  CNVFP4_GLOBAL_DEN = 2688.0;

var
  SCALE_SUFFIX:    string = '.scale';
  WEIGHT_SUFFIX:   string = '.weight';
  AMAX_SUFFIX:     string = '_weight_amax';
  OUTERDEN_SUFFIX: string = '_weight_outer_scale_denominator';

  // Layout des 2 nibbles FP4 d'un octet, COTE SAFETENSORS (vue), pas cote GGUF natif.
  // Vrai  = octet j -> elem 2*j (low) / elem 2*j+1 (high)   (packing "par paires", torchao)
  // Faux  = octet j -> elem j  (low) / elem j+Block/2 (high) (packing "GGML")
  // NVFP4 (Inkling) : Vrai verifie par trace. MXFP4 (GPT-OSS) : meme packeur -> Vrai attendu.
  FP4_PAIR_INTERLEAVE: Boolean = True;

  // Denominateur canonique NVFP4 : 448 (UE4M3 max fini) * 6 (kvalue FP4 max) = 2688.
  // = ce qu'encode deja "outer_scale_denominator" dans les checkpoints torchao/NVIDIA.
  //NVFP4_GLOBAL_DEN : Single = 2688.0;

type
  TOnOuterProgress = reference to procedure(ADone, ATotal: Int64; const ACurName: string);
  TOnOuterDone     = reference to procedure(ACreated, ASkipped: Integer; const AErr: string);

// Nombre d'experts d'un tensor MoE = la dimension la plus lente (Dims[High]).
// 1D/2D -> 1 expert (scale globale).
function ExpertCountForTensor(T: TGGUFTensorInfo): Int64;
// Elements contigus par expert (les experts sont la dim la plus lente = outermost).
function ElemsPerExpertForTensor(T: TGGUFTensorInfo): Int64;

// Passe 1 sur DISQUE : dequant "pure" du source (sans outer, sans user-scale)
// via TTensorReader, et amax par expert -> outer[].
// Retourne False si le tensor n'est pas quantifiable en NVFP4 (Cols non mult de 64).
function ComputeOuterScalesFromSource(T: TGGUFTensorInfo; out Outer: TArrayOfSingle;
                        out ElemsPerExp: Int64; Den: Single = -1): Boolean;

// Passe 1 sur le MODELE de sortie : pour tout tensor dont la CIBLE est NVFP4 et
// le source n'est ni NVFP4 ni une vue, calcule les outer et SYNTHETISE le
// tensor "<weight>.scale" (F32, IsMemData) pour que la passe EN-TETE l'inclusse.
// NE met PAS T.OuterScalesValid (sinon le reader multiplierait au lieu de diviser).
procedure PrepareNVFP4OuterScalesForTarget(Model: TGGUFFile);



// Renvoie la vue et RATTACHE l'echelle de bloc (FPScaleFile/FPScaleBase) + l'outer (EScaleVals).
function DetectSafeView(T: TGGUFTensorInfo; const DataDType: string;
  Entries: TDictionary<string, TSafeTensorEntry>): Integer;


function BuildSafeEntryIndex(Meta: TSafeTensorsMeta): TDictionary<string, TSafeTensorEntry>;

function BuildGGUFTensorIndex(Model: TGGUFFile): TDictionary<string, TGGUFTensorInfo>;

/// Absorbe dans un .scale : ne pas ajouter comme tenseur normal
function IsAbsorbedFpMetaEntry(const EntryName: string): Boolean;

procedure RelinkOuterScaleTensors(Model: TGGUFFile);

/// Calcule amax/den, cree le tenseur .scale (F32 [n], IsMemData) et le lie au poids.
function TryAttachOuterScaleFromSafe(var T: TGGUFTensorInfo; Model: TGGUFFile;
  Entries: TDictionary<string, TSafeTensorEntry>): TGGUFTensorInfo;

/// Lien des <weight>.scale deja presents dans un GGUF charge + pre-lecture des valeurs
function TryAttachOuterScaleFromGGUF(Model: TGGUFFile): Integer;

/// Valeurs F32 d'un tenseur .scale (mem / transposé / fichier source via mmap)
function GetOuterScaleValues(ScaleT: TGGUFTensorInfo): TArrayOfSingle;

/// Calcule (1 passe via TTensorReader NoSim) l'outer par expert d'UN poids
/// dont la CIBLE est NVFP4 et le SOURCE n'est pas NVFP4/vue, et la stocke
/// DIRECTEMENT sur le poids (OuterScalesValues + FMemData + OuterScalesValid).
/// Ne cree AUCUN tensor, ne touche PAS au Model. Idempotent + garde anti-rentree.
function EnsureNVFP4OuterScales(T: TGGUFTensorInfo): Boolean;

/// True si ce poids est un candidat NVFP4-cible sans outer prete.
function NeedsNVFP4Outer(T: TGGUFTensorInfo): Boolean;


/// Garde-fou : vrai pour tout ce qui ne doit JAMAIS etre re-quantifie
function IsFpMetaTensor(const Name: string): Boolean;

/// Applique une echelle par expert sur un buffer F32. Base = index global 1er elem.
procedure ApplyExpertScaleArr(Dest: System.PSingle; n, Base: Int64; const Scales: TArrayOfSingle; ElemsPerExp: Int64; Inverse: Boolean = False);

/// Echelle E8M0 par bloc. Local=True => pScales[0..] correspond aux blocs de Dest.
/// Local=False => pScales[base div block ..] (index global).
procedure ApplyBlockE8M0Scale(Dest: PSingle; n, Base: Int64; pScales: PByte; Block: Integer; Local: Boolean = True);

procedure DequantI8AsFP4(const pData, pScales: PByte; Dest: PSingle; nElem, BlockSize: Int64; ScaleFn: TFpScaleFn; OuterScale: Single = 1.0);




implementation

uses uMMAPReader, uTensorStreamReader, uAppConfig, uGGUFWriter, uEditTensors,
     uGgmlQuants, System.Threading;


function ExpertCountForTensor(T: TGGUFTensorInfo): Int64;
begin
  if (T = nil) or (Length(T.Dims) < 3) then
    Result := 1
  else
    Result := T.Dims[High(T.Dims)];   // expert = dim la plus lente (outermost)
  if Result <= 0 then
    Result := 1;
end;

function ElemsPerExpertForTensor(T: TGGUFTensorInfo): Int64;
var
  nexp: Int64;
begin
  if T = nil then Exit(0);
  nexp := ExpertCountForTensor(T);
  if nexp <= 0 then
    Result := T.TotElems
  else if (T.TotElems mod nexp) = 0 then
    Result := T.TotElems div nexp
  else
    Result := T.TotElems;             // layout non-MoE : un seul "expert"
end;


function ComputeOuterScalesFromSourceTR(T: TGGUFTensorInfo; out Outer: TArrayOfSingle; out ElemsPerExp: Int64; Den: Single = -1): Boolean;
var
  R: TTensorReader;
  nexp, epe, idx, base, j, nv: Int64;
  MaxArr: TArrayOfSingle;
  av: Single;
begin
  Outer := nil;
  ElemsPerExp := 0;
  Result := False;
  if T = nil then
    Exit;
  if Den <= 0 then
    Den := CNVFP4_GLOBAL_DEN;
    // Un NVFP4 / une vue NVFP4_ST a DEJA ses outer : ne pas recalculer.
  if (T.TensorTypeOrg = GGML_TYPE_NVFP4) or (GGML_IsSTType(T.TensorTypeOrg)) then
    Exit;

  // Cible NVFP4 => Cols (Dims[0]) multiple de QK_NVFP4 (64).
  if (Length(T.Dims) = 0) or (T.Dims[0] mod QK_NVFP4 <> 0) then
  begin
    LogW('[NVFP4] %s : Cols=%d non multiple de 64 -> NVFP4 impossible', [string(T.Name), T.Dims[0]]);
    Exit;
  end;

  nexp := ExpertCountForTensor(T);
  epe := ElemsPerExpertForTensor(T);
  if (nexp <= 0) or (epe <= 0) then
    Exit;
  ElemsPerExp := epe;

  SetLength(MaxArr, nexp);
  for idx := 0 to nexp - 1 do
    MaxArr[idx] := 0.0;

  // Passe 1 : dequant PURE (NoSim) du type SOURCE, SANS outer et SANS user-scale.
  R := TTensorReader.CreateEx(T, False, True);   // Raw=False, NoSim=True
  try
    if not R.Ok then
      Exit;
    R.SetOutScale(1.0);  // ignore cfg.UserFP_Scale
    idx := 0;
    while idx < T.TotElems do
    begin
      if not R.ReadAt(idx) then
        Break;
      nv := R.Valid;
      if nv <= 0 then
        Break;
      base := R.BlockBase;                         // = FBlkBase du bloc courant
      for j := 0 to nv - 1 do
      begin
        av := Abs(R.F32Data[j]);
        if av > MaxArr[(base + j) div epe] then
          MaxArr[(base + j) div epe] := av;
      end;
      Inc(idx, nv);
    end;
  finally
    R.Free;
  end;

  // outer = amax/den
  SetLength(Outer, nexp);
  for idx := 0 to nexp - 1 do
    if (MaxArr[idx] > 0) and not IsNan(MaxArr[idx]) then
      Outer[idx] := MaxArr[idx] / Den
    else
      Outer[idx] := 1.0;

  Result := True;
end;

function ComputeOuterScalesFromSource(T: TGGUFTensorInfo; out Outer: TArrayOfSingle; out ElemsPerExp: Int64; Den: Single = -1): Boolean;
const
  CHUNK_BYTES = 1 shl 20;                 // 1 Mo de brut / passe
var
  TotElems, epe, nexp, eStart, eCount, oct, perTr, nTr, j, e, d1: Int64;
  SrcE, SrcBy, DstE, DstBy, PPC, dataStart, chunkElems: Int64;
  RawType, UseImpl: Integer;
  UseDLL: Boolean;
  RawBuf: TBytes;
  F32Buf: array of Single;
  MaxArr: TArrayOfSingle;
  Stream: TFileStream;
  path: string;
  av: Single;
  ErrFlag: Integer;

  function ReadRaw(Dest: PByte; off, cnt: Int64): Boolean;
  var
    got, rd: Integer;
  begin
    Result := True;
    rd := 0;
    Stream.Position := off;
    while rd < cnt do
    begin
      got := Stream.Read(Dest[rd], cnt - rd);
      if got <= 0 then
        Exit(False);
      Inc(rd, got);
    end;
  end;

begin
  Outer := nil;
  ElemsPerExp := 0;
  Result := False;
  if T = nil then
    Exit;
  //if Den <= 0 then
  //  Den := cfg.NVFP4Denominator;
  if Den <= 0 then
    Den := CNVFP4_GLOBAL_DEN;
  if (T.TensorTypeOrg = GGML_TYPE_NVFP4) or GGML_IsSTType(T.TensorTypeOrg) then
    Exit;
  if (Length(T.Dims) = 0) or (T.Dims[0] mod QK_NVFP4 <> 0) then
  begin
    LogW('[NVFP4] %s : Cols=%d non multiple de 64 -> NVFP4 impossible', [string(T.Name), T.Dims[0]]);
    Exit;
  end;

  TotElems := T.TotElems;
  if TotElems <= 0 then
    Exit;
  if not GGML_ComputeSimBlocks(T.TensorTypeOrg, T.TensorType, False, SrcE, SrcBy, DstE, DstBy, PPC) then
    Exit;

  if T.TensorTypeST > 0 then
    RawType := T.TensorTypeST
  else
    RawType := T.TensorTypeOrg;
  UseImpl := T.UseImpl;
  UseDLL := (UseImpl = 0) or (UseImpl = 2);

  nexp := ExpertCountForTensor(T);
  epe := ElemsPerExpertForTensor(T);
  if (nexp <= 0) or (epe <= 0) then
    Exit;
  ElemsPerExp := epe;
  SetLength(MaxArr, nexp);
  FillChar(MaxArr[0], nexp * SizeOf(Single), 0);

  path := '';
  if T.IsTransposed and (T.TransposFile <> '') and FileExists(T.TransposFile) then
  begin
    path := T.TransposFile;
    dataStart := 0;
  end
  else
  begin
    path := T.SourceFile;
    dataStart := T.TensorDataFilePos + T.SourceOffset;
  end;
  if (path = '') or (not FileExists(path)) then
    Exit;

  Stream := TFileStream.Create(path, fmOpenRead or fmShareDenyNone);
  try
    chunkElems := (CHUNK_BYTES div SrcBy) * SrcE;
    if chunkElems < SrcE then
      chunkElems := SrcE;
    SetLength(RawBuf, (chunkElems div SrcE) * SrcBy);
    ErrFlag := 0;

    eStart := 0;
    while (eStart < TotElems) and (ErrFlag = 0) do
    begin
      eCount := Min(TotElems - eStart, chunkElems);
      eCount := (eCount div SrcE) * SrcE;            // blocs entiers
      if eCount <= 0 then
        Break;
      oct := (eCount div SrcE) * SrcBy;

      // clamp dernier chunk à la taille fichier (ByteSize parfois trompeur)
      d1 := Stream.Size - (dataStart + (eStart div SrcE) * SrcBy);
      if d1 < oct then
      begin
        oct := (d1 div SrcBy) * SrcBy;
        if oct <= 0 then
          Break;
        eCount := (oct div SrcBy) * SrcE;
      end;

      if not ReadRaw(@RawBuf[0], dataStart + (eStart div SrcE) * SrcBy, oct) then
      begin
        LogE('[NVFP4] %s : lecture courte a l''elem %d', [string(T.Name), eStart]);
        ErrFlag := 1;
        Break;
      end;

      SetLength(F32Buf, eCount);

      perTr := eCount div Max(1, TThread.ProcessorCount);
      perTr := ((perTr + SrcE - 1) div SrcE) * SrcE;
      if perTr < SrcE then
        perTr := SrcE;
      nTr := (eCount + perTr - 1) div perTr;

      try
        TParallel.for (0, nTr - 1,
          procedure(id: Integer)
          var
            s, c, ro: Int64;
          begin
            if ErrFlag <> 0 then
              Exit;
            s := id * perTr;
            c := Min(perTr, eCount - s);
            if (c <= 0) or ((c mod SrcE) <> 0) then
              Exit;
            ro := (s div SrcE) * SrcBy;
            DeQuant(@RawBuf[ro], @F32Buf[s], c, RawType, UseDLL);  // sous-plages disjointes
          end);
      except
        on e: Exception do
        begin
          LogE('[NVFP4] %s : DeQuant @%d : %s', [string(T.Name), eStart, e.Message]);
          ErrFlag := 1;
        end;
      end;
      if ErrFlag <> 0 then
        Break;

      // Amax par expert : reduction sequentielle (buffer chaud)
      for j := 0 to eCount - 1 do
      begin
        av := Abs(F32Buf[j]);
        if av > 0 then
        begin
          e := (eStart + j) div epe;
          if e >= nexp then
            e := nexp - 1;
          if av > MaxArr[e] then
            MaxArr[e] := av;
        end;
      end;

      Inc(eStart, eCount);
    end;

    if ErrFlag = 0 then
    begin
      SetLength(Outer, nexp);
      for e := 0 to nexp - 1 do
        if (MaxArr[e] > 0) and not IsNan(MaxArr[e]) then
          Outer[e] := MaxArr[e] / Den
        else
          Outer[e] := 1.0;
      Result := True;
    end;
  finally
    Stream.Free;
    SetLength(RawBuf, 0);
    SetLength(F32Buf, 0);
  end;
end;


procedure PrepareNVFP4OuterScalesForTarget(Model: TGGUFFile);
var
  i, j: Integer;
  T: TGGUFTensorInfo;
  Target, Org: Integer;
  Outer: TArrayOfSingle;
  epe, nexp: Int64;
  sName: string;
  ST: TGGUFTensorInfo;
begin
  if Model = nil then Exit;

  for i := 0 to Model.Tensors.Count - 1 do
  begin
    T := TGGUFTensorInfo(Model.Tensors[i]);
    if (T = nil) or (not T.Keep) then Continue;
    if T.IsMemData then Continue;
    if T.OuterScaleTensor <> nil then Continue;   // deja fait / deja un scale legit

    Org    := T.TensorTypeOrg;
    Target := T.TensorType;

    // On agit UNIQUEMENT quand la CIBLE est NVFP4 et que le SOURCE ne l'est pas
    // (upcast / requant vers NVFP4) et que le source n'est pas une vue FP4
    // (la vue a deja ses outer venant des metadonnees ST).
    if (Target <> GGML_TYPE_NVFP4) then Continue;
    if (Org = GGML_TYPE_NVFP4) then Continue;     // deja NVFP4 : son .scale vient du source
    if GGML_IsSTType(Org) then Continue;

    if not ComputeOuterScalesFromSource(T, Outer, epe) then
      Continue;                                   // pas quantifiable en NVFP4
    nexp := Length(Outer);
    if nexp <= 0 then Continue;

    // Synthese du tensor "<weight>.scale" F32 [nexp], DONNEES EN RAM.
    // (meme convention de nommage que TryAttachOuterScaleFromSafe)
    ST := TGGUFTensorInfo.Create;
    sName := string(T.Name);
    if EndsText(WEIGHT_SUFFIX, sName) then
      sName := Copy(sName, 1, Length(sName) - Length(WEIGHT_SUFFIX))
    else
      Continue;
    ST.Name        := sName + SCALE_SUFFIX;
    ST.NameOrg     := sName + SCALE_SUFFIX;
    ST.IsNameMapped := False;
    ST.IsMemData   := True;
    ST.NDims       := 1;
    SetLength(ST.Dims, 1);
    ST.Dims[0]     := nexp;
    ST.Cols        := nexp; ST.Rows := 1; ST.TotElems := nexp;
    ST.TensorTypeOrg  := GGML_TYPE_F32;
    ST.TensorType     := GGML_TYPE_F32;
    ST.IsConverted    := False;
    ST.IsSafetensors  := False;
    ST.ByteSize       := nexp * 4; ST.ByteSizeOrg := nexp * 4;
    ST.SetMemDataSingles(Outer);
    ST.SourceId      := T.SourceId; ST.Keep := True;
    ST.LayerCount    := T.LayerCount; ST.LayerIndex := T.LayerIndex;
    ST.TensorPatternName := T.TensorPatternName + SCALE_SUFFIX;

    Model.Tensors.Add(ST);
    T.OuterScaleTensor   := ST;            // lu par le writer (GetOuterScaleValues)
    T.OuterScalesValues  := Outer;         // lu par le reader pour la SIM (graphe)
    T.OuterScalesValid   := True;          // sim = Quant(source/outer) -> Dequant*outer
    T.OuterFromSource  := False;  // outer de CIBLE, pas du source
    LogN('[NVFP4] outer synthetise pour %s | experts=%d | amax0=%.6g..%.6g',
      [string(T.Name), nexp, Outer[0], Outer[nexp-1]]);
  end;
end;



{ Résout le nom de l'entree d'ECHELLE correspondant a un nom de DATA,
  en couvrant les conventions connues. Un seul endroit, extensible.
  - '..._weight'   -> '..._weight_scale'   (NVFP4 / FP8-block)
  - '..._proj_blocks' -> '..._proj_scales' (torchao / GPT-OSS MXFP4)
  - fallback       -> '..._scale'
}
function ResolveScaleName(const DataName: string): string;
const
  DATA_SUFFIXES: array [0 .. 1] of record d, s: string; end =
    ((d: '_blocks'; s: '_scales'),   // torchao : down_proj_blocks -> down_proj_scales
     (d: '_proj';   s: '_scales'));  // (garde si un checkpoint nomme *_proj sans blocks)
var
  i: Integer;
begin
  // 1) suffixe special _blocks/_proj -> _scales
  for i := 0 to High(DATA_SUFFIXES) do
    if EndsText(DATA_SUFFIXES[i].d, DataName) then
      Exit(Copy(DataName, 1, Length(DataName) - Length(DATA_SUFFIXES[i].d))
           + DATA_SUFFIXES[i].s);
  // 2) convention generale : on ajoute _scale (w13_weight -> w13_weight_scale)
  Result := DataName + '_scale';
end;


//Dims[0] = Cols
//Dims[1..] = Rows / batch / experts
procedure ApplySafeViewDims(T: TGGUFTensorInfo);
var
  i: Integer;
  rawProd : Integer;
  rawCount: Int64;
begin
  if T = nil then
    Exit;
  // Copie des dims physiques d'origine.
  SetLength(T.DimsST, Length(T.Dims));
  for i := 0 to High(T.Dims) do
    T.DimsST[i] := T.Dims[i];

  rawProd := Length(T.DimsST);
  rawCount := ProdInt64(T.DimsST);

  if (rawProd > 0) and (T.ByteSizeST > 0) and (Length(T.Dims) > 0) then
    if rawCount = T.ByteSizeST then
      if (T.TensorTypeOrg = GGML_TYPE_NVFP4_ST) or (T.TensorTypeOrg = GGML_TYPE_MXFP4_ST) then
        T.Dims[0] := T.DimsST[0] * 2;

  T.NDims := Cardinal(Length(T.Dims));
  T.TotElems := ProdInt64(T.Dims);

  if Length(T.Dims) > 0 then
    T.Cols := T.Dims[0]
  else
    T.Cols := T.TotElems;

  if (T.Cols > 0) then
    T.Rows := T.TotElems div T.Cols
  else
    T.Rows := 1;

  T.ByteSizeOrg := T.ByteSizeST;
  if not T.IsConverted then
    T.ByteSize := T.ByteSizeST;
end;


// Renvoie la vue et RATTACHE l'echelle de bloc (FPScaleFile/FPScaleBase) + l'outer (EScaleVals).
// Classe la vue ET rattache l'echelle de BLOC. NE TOUCHE PAS _amax/_denom/EScaleVals/.scale.
function DetectSafeView(T: TGGUFTensorInfo; const DataDType: string;
  Entries: TDictionary<string, TSafeTensorEntry>): Integer;
var
  Base, sScaleName: string;
  ES: TSafeTensorEntry;
  VPB, Ratio: Int64;
begin
  Result := -1;
    if (T = nil) or (not T.IsSafetensors) or (Entries = nil) then Exit;

  // À ce stade TensorTypeOrg est le brut
  // (I8 / F8_E4M3) posé par UpdateTensorInput.
  T.TensorTypeOrg := T.TensorTypeST;

  // VPB = VALEURS PAR OCTET DE DATA (fonction du DTYPE SOURCE de la data) ---
  if SameText(DataDType, 'F8_E4M3') then
    VPB := 1
  else if SameText(DataDType, 'U8') or SameText(DataDType, 'I8') then
    VPB := 2
  else
    Exit;

  Base := string(T.NameOrg);
  if (Base = '') or (T.ByteSize <= 0) then  Exit;

  sScaleName := ResolveScaleName(Base);
  ES := nil;
  if not Entries.TryGetValue(sScaleName, ES) then
    Entries.TryGetValue(Base + '_scales', ES);
  if (ES = nil) or (ES.ByteSize <= 0) then Exit;

  Ratio := (T.ByteSize * VPB) div ES.ByteSize;

  if VPB = 2 then
  begin
    if SameText(ES.DType, 'F8_E4M3') and (Ratio = FP4_BLOCK) then
      Result := GGML_TYPE_NVFP4_ST
    else if SameText(ES.DType, 'U8') and (Ratio = QK_MXFP4) then
      Result := GGML_TYPE_MXFP4_ST;
  end
  else if VPB = 1 then
  begin
    if SameText(ES.DType, 'U8') and (Ratio = QK_MXFP4) then
      Result := GGML_TYPE_MXFP8_ST;
  end;

  if Result < 0 then Exit;

  T.STScalesBlkFileName := ES.SourceFile;
  T.STScalesBlkBaseOffs := ES.HeaderDataStart + ES.OffsetStart;
  T.TensorTypeOrg := Result;       // logique *_ST
  T.TensorType    := Result;
  ApplySafeViewDims(T);
end;

function TryAttachOuterScaleFromSafe(var T: TGGUFTensorInfo; Model: TGGUFFile;
  Entries: TDictionary<string, TSafeTensorEntry>): TGGUFTensorInfo;
var
  Base, sName: string;
  EA, ED: TSafeTensorEntry;
  DA, DD: TBytes;
  V: TArrayOfSingle;
  den: Single; n, i, len_w: Integer;
  ST: TGGUFTensorInfo;
begin
  Result := nil;
  // OUTER par expert = NVFP4 UNIQUEMENT (la vue de BLOC est rattachee par DetectSafeView).
  if (T = nil) or (T.TensorTypeOrg <> GGML_TYPE_NVFP4_ST) then
    Exit;

  Base := string(T.NameOrg);                       // 'model.llm.layers.0.mlp.experts.w13_weight'
  len_w := Length('_weight');
  if not EndsText('_weight', Base) then
    Exit;
  Base := Copy(Base, 1, Length(Base) - len_w);

  if not Entries.TryGetValue(Base + AMAX_SUFFIX, EA) then
    Exit;
  if not Entries.TryGetValue(Base + OUTERDEN_SUFFIX, ED) then
  begin
    LogW('[FPSCALE] %s : amax sans outer_scale_denominator -> .scale non cree', [Base]);
    Exit;
  end;

  try
    DA := LoadSafeTensorData(EA.SourceFile, EA);
    DD := LoadSafeTensorData(ED.SourceFile, ED);
  except
    on E: Exception do
    begin
      LogW('[FPSCALE] lecture metadata echouee %s : %s', [Base, E.Message]);
      Exit;
    end;
  end;

  n := Length(DA) div 4;
  if (n = 0) or (Length(DD) < 4) then Exit;
  den := PSingle(@DD[0])^;
  if (den = 0) or IsNan(den) then
  begin
    LogW('[FPSCALE] %s : outer_scale_denominator=%g -> .scale non cree', [Base, den]);
    Exit;
  end;

  SetLength(V, n);
  for i := 0 to n - 1 do
    V[i] := PSingle(@DA[0])[i] / den;              // den encode deja 448*6

  // tenseur synthetise : F32 [n], DONNEES EN MEMOIRE
  ST := TGGUFTensorInfo.Create;
  sName := string(T.Name);
  if EndsText('.weight', sName) then
    sName := Copy(sName, 1, Length(sName) - 7);
  ST.Name := sName + SCALE_SUFFIX;
  ST.NameOrg := Base + SCALE_SUFFIX;
  ST.IsNameMapped := T.IsNameMapped;
  ST.IsMemData := True;
  ST.NDims := 1;
  SetLength(ST.Dims, 1);
  ST.Dims[0] := n;
  ST.Cols := n; ST.Rows := 1; ST.TotElems := n;
  ST.TensorTypeOrg := GGML_TYPE_F32;
  ST.TensorType := GGML_TYPE_F32;
  ST.IsConverted := False;
  ST.IsSafetensors := False;
  ST.ByteSize := n * 4; ST.ByteSizeOrg := n * 4;
  ST.SetMemDataSingles(V);
  ST.SourceId := T.SourceId; ST.Keep := True;
  ST.LayerCount := T.LayerCount; ST.LayerIndex := T.LayerIndex;
  ST.TensorPatternName := T.TensorPatternName + SCALE_SUFFIX;
  Model.Tensors.Add(ST);
  T.OuterScaleTensor := ST;
  T.OuterScalesValues := V;   // partage refcount (0 copie)
  T.OuterScalesValid := True;
  T.OuterFromSource  := True;
  Result := ST;
end;



function TryAttachOuterScaleFromGGUF(Model: TGGUFFile): Integer;
var
  idx: TDictionary<string, TGGUFTensorInfo>;
  i: Integer;
  S, W: TGGUFTensorInfo;
  V: TArrayOfSingle;
  sName, bName, wName: string;
  Found: TGGUFTensorInfo;
  { Nombre attendu d'échelles externes :
  - 2D : 1 ,  3D MoE : Dims[2] = nombre d'experts }
  function TensorOuterScaleExpectedCount(T: TGGUFTensorInfo): Int64;
  var
    i: Integer;
  begin
    Result := 1;
    if T = nil then
      Exit;

    if T.NDims <= 2 then
      Exit(1);

    if Length(T.Dims) > 2 then
    begin
      Result := T.Dims[High(T.Dims)];//1;
    end;
  end;
begin
  Result := 0;
  if (Model = nil) or (not cfg.NVFP4AttachOuterScales) then Exit;
  idx := BuildGGUFTensorIndex(Model);
  try
    for i := 0 to Model.Tensors.Count - 1 do
    begin
      S := TGGUFTensorInfo(Model.Tensors[i]);
      sName := string(S.Name);
      if not IsFpMetaTensor(sName) then
        Continue;       // doit finir par SCALE_SUFFIX
      if S.IsMemData then
        Continue;  // deja synthetise ici -> pas de re-lecture disque

      bName := Copy(sName, 1, Length(sName) - Length(SCALE_SUFFIX));
      // poids = '<base>.weight' (ou '<base>' si le base finissait deja par .weight)
      wName := bName + WEIGHT_SUFFIX;
      if not idx.TryGetValue(wName, Found) then
        if not idx.TryGetValue(bName, Found) then
          Continue;   // robuste aux noms '...ffn_down.weight.scale'
      W := Found;

      V := GetOuterScaleValues(S);
      if Length(V) = 0 then
        Continue;

      if Length(V) <> TensorOuterScaleExpectedCount(W) then
      begin
        LogW('[FPSCALE] %s : .scale=%d attendu=%d -> ignoree', [string(W.Name), Length(V), TensorOuterScaleExpectedCount(W)]);
        W.OuterScaleTensor := nil;
        W.OuterScalesValues := nil;
        W.OuterScalesValid := False;
        W.OuterFromSource  := False;
      end
      else
      begin
        W.OuterScaleTensor := S;
        W.OuterScalesValues := V;
        W.OuterScalesValid := True;
        W.OuterFromSource  := True;
        LogT('[FPSCALE] %s <-> .scale (GGUF)', [string(S.Name)]);
        Inc(Result);
      end;
    end;
  finally
    idx.Free;
  end;
  if Result > 0 then
    LogN('[FPSCALE] %d tenseur(s) lies a leur .scale (GGUF)', [Result]);
end;


function IsFpMetaTensor(const Name: string): Boolean;
begin
  Result := EndsText(SCALE_SUFFIX, Name);
end;

function IsAbsorbedFpMetaEntry(const EntryName: string): Boolean;
begin
  Result := EndsText(AMAX_SUFFIX, EntryName) or EndsText(OUTERDEN_SUFFIX, EntryName);
end;

function BuildSafeEntryIndex(Meta: TSafeTensorsMeta): TDictionary<string, TSafeTensorEntry>;
var i: Integer;
begin
  // TIStringComparer.Ordinal = comparateur binaire, comme l'ancien "TStringDictionary"
  Result := TDictionary<string, TSafeTensorEntry>.Create();
  for i := 0 to Meta.Entries.Count - 1 do
    Result.AddOrSetValue(Meta.Entries[i].Name, Meta.Entries[i]);
end;

function BuildGGUFTensorIndex(Model: TGGUFFile): TDictionary<string, TGGUFTensorInfo>;
var
  i: Integer;
  sName: string;
begin
  Result := TDictionary<string, TGGUFTensorInfo>.Create();
  if Model = nil then
    Exit;
  for i := 0 to Model.Tensors.Count - 1 do
  begin
    sName := string(TGGUFTensorInfo(Model.Tensors[i]).Name);
    if Result.ContainsKey(sName) then
      LogW('[BuildGGUFTensor] Duplicate Tensor : ' + sName);
    Result.AddOrSetValue(sName, TGGUFTensorInfo(Model.Tensors[i]));
  end;

end;

procedure RelinkOuterScaleTensors(Model: TGGUFFile);
var
  idx: TDictionary<string, TGGUFTensorInfo>;
  i: Integer; W: TGGUFTensorInfo; bName, wName: string; S: TGGUFTensorInfo;
begin
  if Model = nil then Exit;
  idx := BuildGGUFTensorIndex(Model);
  try
    for i := 0 to Model.Tensors.Count - 1 do
    begin
      W := TGGUFTensorInfo(Model.Tensors[i]);
      if (W = nil) or EndsText(SCALE_SUFFIX, string(W.Name)) then Continue;
      // poids dont OuterScaleTensor pointe ailleurs (objet d'un autre modèle) -> re‑lie par nom
      if (W.OuterScaleTensor <> nil) and
         (idx.TryGetValue(string(W.OuterScaleTensor.Name), S) = False or (S <> W.OuterScaleTensor)) then
      begin
        // cherche le .scale dans CE modèle
        bName := string(W.Name);
        if EndsText(WEIGHT_SUFFIX, bName) then
          bName := Copy(bName, 1, Length(bName) - Length(WEIGHT_SUFFIX));
        wName := bName + SCALE_SUFFIX;
        if idx.TryGetValue(wName, S) then
          W.OuterScaleTensor := S;
        // sinon on laisse : Prepare le créera s'il faut
      end;
    end;
  finally
    idx.Free;
  end;
end;


function GetOuterScaleValues(ScaleT: TGGUFTensorInfo): TArrayOfSingle;
var
  fs: TFileStream;
  mm: TMMAPReader;
  n: Integer;
  off: Int64;
begin
  Result := nil;
  if ScaleT = nil then Exit;
  n := ScaleT.TotElems;
  if n <= 0 then Exit;

  if ScaleT.IsMemData and (Length(ScaleT.FMemData) >= n * 4) then
  begin
    SetLength(Result, n);
    Move(ScaleT.FMemData[0], Result[0], n * 4);
    Exit;
  end;

  SetLength(Result, n);
  try
    if (ScaleT.IsTransposed) and (ScaleT.TransposFile <> '') and
       FileExists(ScaleT.TransposFile) then
    begin
      fs := TFileStream.Create(ScaleT.TransposFile, fmOpenRead or fmShareDenyNone);
      try
        fs.Position := 0;
        if fs.Read(Result[0], n * 4) <> n * 4 then SetLength(Result, 0);
      finally
        fs.Free;
      end;
    end
    else if (ScaleT.SourceFile <> '') and FileExists(ScaleT.SourceFile) then
    begin
      mm := TMMAPReader.Create(ScaleT.SourceFile);
      try
        off := ScaleT.TensorDataFilePos + ScaleT.SourceOffset;
        if (off >= 0) and (off + n * 4 <= mm.Size) then
        begin
          mm.Position := off;
          mm.ReadBuffer(Result[0], n * 4);
        end
        else
          SetLength(Result, 0);
      finally
        mm.Free;
      end;
    end
    else
      SetLength(Result, 0);
  except
    on E: Exception do
    begin
      LogW('[FPSCALE] lecture echouee : %s', [E.Message]);
      SetLength(Result, 0);
    end;
  end;
end;

function NeedsNVFP4Outer(T: TGGUFTensorInfo): Boolean;
begin
  Result := (T <> nil) and (not T.IsMemData) and (not T.OuterScalesValid) and
            (T.TensorType = GGML_TYPE_NVFP4) and           // cible NVFP4
            (T.TensorTypeOrg <> GGML_TYPE_NVFP4) and        // pas deja natif
            (not GGML_IsSTType(T.TensorTypeOrg));           // vue ST a deja son outer (ST meta)
end;

function EnsureNVFP4OuterScales(T: TGGUFTensorInfo): Boolean;
var
  Outer: TArrayOfSingle;
  epe: Int64;
  n: Integer;
begin
  // Dejà valide ? -> rien a faire (cache sur le poids).
  if (T <> nil) and T.OuterScalesValid then
    Exit(True);
  if not NeedsNVFP4Outer(T) then
    Exit(False);

  if not ComputeOuterScalesFromSource(T, Outer, epe) then
    Exit(False);   // Cols non mult de 64 / reader KO : deja logge

  // Stockage AUTONOME sur le poids (pas de tensor, pas de Model) :
  n := Length(Outer);
  T.OuterScalesValues := Outer;     // Singles -> pour le reader (sim)
  if not T.IsMemData then           // octets -> pour le writer (.scale) ; FMemData=payload si IsMemData
    T.SetMemDataSingles(Outer);     // remplit T.FMemData (et NE met PAS IsMemData : on le force a False)
  T.IsMemData := False;             // le poids reste 'sur disque' ; FMemData ici = outer uniquement

  // ON valide en DERNIER, apres avoir rempli, pour qu'un DoSim concurrent ne voie
  // jamais un etat 'valide mais pas rempli'.
  T.OuterScalesValid := True;
  T.OuterFromSource  := False;  // outer de CIBLE, pas du source
  LogT('[NVFP4] outer calculee (lazy) pour %s | experts=%d', [string(T.Name), n]);
  Result := True;
end;


// Applique une echelle par expert sur un buffer F32. Base = index global 1er elem.
procedure ApplyExpertScaleArr(Dest: System.PSingle; n, Base: Int64; const Scales: TArrayOfSingle; ElemsPerExp: Int64; Inverse: Boolean = False);
var
  e, i, segEnd: Int64;
  s: Single;
begin
  try
    if (Length(Scales) = 0) or (ElemsPerExp <= 0) or (n <= 0) then
      Exit;
    i := 0;
    while i < n do
    begin
      e := (Base + i) div ElemsPerExp;
      if e >= Length(Scales) then
        Break;
      segEnd := Min(n, (e + 1) * ElemsPerExp - Base);
      s := Scales[e];
      if Inverse then
      begin
        if (s = 0.0) or IsNan(s) then
        begin
          i := segEnd;
          Continue;
        end;  // expert vide : pas de 0/0
        if s <> 1.0 then
          while i < segEnd do
          begin
            Dest[i] := Dest[i] / s;
            Inc(i);
          end
        else
          i := segEnd;
      end
      else
      begin
        if (s <> 1.0) and not IsNan(s) then
          while i < segEnd do
          begin
            Dest[i] := Dest[i] * s;
            Inc(i);
          end
        else
          i := segEnd;
      end;
    end;
  except
    on e: Exception do
    begin
      LogE(e.Message + ' n = ' + IntToStr(n) + ' ,  i = ' + IntToStr(i));
    end;
  end;
end;




{ Applique des echelles E8M0 (octet = 2^(code-127)) par bloc, sur F32 deja dequantise.
  pScales contient UNIQUEMENT les echelles des blocs presents dans Dest,
  commence a une FRONTIERE de bloc (i=0 -> k=0). C'est le cas du buffer FSTScalesBuf
  charge par ReadAtHandle dans LoadBlock.  base est RETIRE volontairement pour eviter
  l'AV "index global dans buffer local". }
procedure ApplyBlockE8M0Scale(Dest: PSingle; n, Base: Int64; pScales: PByte; Block: Integer; Local: Boolean);
var
  k, i, segEnd: Int64;
  s: Single;
  code: Byte;
  scaleIdx: Int64;
begin
  if (pScales = nil) or (n <= 0) or (Block <= 0) then Exit;
  i := 0;
  while i < n do
  begin
    if Local then
      scaleIdx := i div Block
    else
      scaleIdx := (Base + i) div Block;
    code := pScales[scaleIdx];
    if code = 255 then
      s := 1.0
    else
      s := Ldexp(1.0, Integer(code) - 127);

    if (s = 1.0) or (s = 0.0) then
    begin
      if i + Block < n then Inc(i, Block) else i := n;
      Continue;
    end;
    segEnd := i + Block; if segEnd > n then segEnd := n;
    while i < segEnd do begin Dest[i] := Dest[i] * s; Inc(i); end;
  end;
end;


procedure DequantI8AsFP4(const pData, pScales: PByte; Dest: PSingle; nElem, BlockSize: Int64; ScaleFn: TFpScaleFn; OuterScale: Single = 1.0);
var
  i, j, base, half: Integer;
  b: Byte;
  d: Single;
begin
  if (nElem <= 0) or (BlockSize <= 0) or (not Assigned(scaleFn)) then Exit;
  if (nElem mod BlockSize) <> 0 then
  begin
    nElem := (nElem div BlockSize) * BlockSize;   // troncature propre sur un bloc complet
    if nElem <= 0 then Exit;
  end;
  half := BlockSize div 2;
  for i := 0 to (nElem div BlockSize) - 1 do
  begin
    d := scaleFn(pScales[i]) * outerScale;
    base := i * BlockSize;
    if FP4_PAIR_INTERLEAVE then // FP4_PAIR_INTERLEAVE
      // octet j = [elem 2*j (low), elem 2*j+1 (high)]
      for j := 0 to half - 1 do
      begin
        b := pData[i * half + j];
        Dest[base + 2 * j]     := kvalues_mxfp4[b and $0F] * d;
        Dest[base + 2 * j + 1] := kvalues_mxfp4[b shr 4] * d;
      end
    else
      // octet j = [elem j (low), elem j+half (high)]   <-- half, PAS 8 (bug MXFP4/32)
      for j := 0 to half - 1 do
      begin
        b := pData[i * half + j];
        Dest[base + j]         := kvalues_mxfp4[b and $0F] * d;
        Dest[base + j + half]  := kvalues_mxfp4[b shr 4] * d;
      end;
  end;
end;


end.

