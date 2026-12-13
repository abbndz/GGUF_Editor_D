unit uGGUFWriter;

interface

uses
  Classes, SysUtils, Winapi.Windows, Contnrs, Math,System.Diagnostics, System.IOUtils,
  uMMAPReader, uBinIO, uGGUFModel, uGGUFTypes, uGGMLTypes, uGgmlQuants, uLog,  uStrUtils,
  Generics.Collections, uGGMLConstants, uSaveProgress;

{$POINTERMATH ON}

type
  TGGUFWriter = class
  public
    class procedure SaveAs(const Model: TGGUFFile; const BaseOut: string; MaxBytesPerPart: Int64;
      DoSeparateMeta: Boolean; OnProgress: TOnSaveProgressEvent; ACancelFlag: PBoolean);
  end;

function WriteSingleFile(const Model: TGGUFFile; const DstFile: string; PartNo, PartTot: Integer; IsMetaPart: Boolean;
  BaseDoneBytes, JobTotalBytes: Int64; ACancelFlag: PBoolean; OnProgress: TOnSaveProgressEvent): Int64;


function EffectiveGGUFOutputTypeForWrite(T: TGGUFTensorInfo): Integer;


implementation

uses
  uGGUFReader, uGGUFParts, System.StrUtils, uTensorStreamReader, uAppConfig,
  uFpScaleMeta,           // ComputeOuterScalesFromSource / ExpertCount... / GetOuterScaleValues

  uGgmlQuantsNVFP4, uGgmlQuantsMXFP4;

const
  MAGIC_GGUF = $46554747;
  CREAD_WRITE_SIZE = 4 * 1024 * 1024;  // budget SOURCE par passe de conversion // 4 MiB : lecture/ecriture brute ($10000; // 64 KiB)
  PROGRESS_TICK_MS = 80;

procedure WriteKVValue(W: TBinWriter; v: TGGUFValue);
var
  i: Integer;
  Exp : Int64;
  { ParsedVals: TArray<Double>; // Cache pour FLOAT32/64
    ParsedInts: TArray<Int64>; // Cache pour entiers
    ParsedBools: TArray<Boolean>;
    ParsedStrs: TArray<AnsiString>; }
begin
  W.WriteI32(Integer(v.ValueType));
  case v.ValueType of
    gvt_UINT8:
      W.WriteU8(v.VU8);
    gvt_INT8:
      W.WriteI8(v.VI8);
    gvt_UINT16:
      W.WriteU16(v.VU16);
    gvt_INT16:
      W.WriteI16(v.VI16);
    gvt_UINT32:
      W.WriteU32(v.VU32);
    gvt_INT32:
      W.WriteI32(v.VI32);
    gvt_UINT64:
      W.WriteU64(v.VU64);
    gvt_INT64:
      W.WriteI64(v.VI64);
    gvt_FLOAT32:
      W.WriteF32(v.VF32);
    gvt_FLOAT64:
      W.WriteF64(v.VF64);
    gvt_BOOL:
      W.WriteBoolI8(v.VBool);
    gvt_STRING:
      W.WriteStringU64(v.VStr);
    gvt_ARRAY:
      begin
      if v.VArr = nil then
        begin
          LogE('[GGUF-W] ARRAY value with nil VArr -> writing empty STRING array', []);
          W.WriteI32(Integer(gvt_STRING)); W.WriteU64(0);
          Exit;
        end;

        if (v.VArr.ElemType = gvt_STRING) and not v.VArr.IsStringArray then
          raise EGGUF.Create('ARRAY STRING incoherent (IsStringArray=False)');

        W.WriteI32(Integer(v.VArr.ElemType));

        if v.VArr.IsStringArray then
        begin
          W.WriteU64(UInt64(v.VArr.StrItems.Count));
          case v.VArr.ElemType of
            gvt_UINT8:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteU8(pStrToUInt8(v.VArr.StrItems[i]));
            gvt_INT8:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteI8(ShortInt(pStrToInt64(v.VArr.StrItems[i])));
            gvt_UINT16:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteU16(pStrToUInt16(v.VArr.StrItems[i]));
            gvt_INT16:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteI16(SmallInt(pStrToInt64(v.VArr.StrItems[i])));
            gvt_UINT32:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteU32(pStrToUInt32(v.VArr.StrItems[i]));
            gvt_INT32:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteI32(pStrToInt32(v.VArr.StrItems[i]) );//StrToInt(Trim(v.VArr.StrItems[i])));
            gvt_UINT64:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteU64(pStrToUInt64(v.VArr.StrItems[i]));
            gvt_INT64:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteI64(pStrToInt64(v.VArr.StrItems[i]));
            gvt_FLOAT32:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteF32(pStrToFloat(v.VArr.StrItems[i]));
            gvt_FLOAT64:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteF64(pStrToFloat(v.VArr.StrItems[i]));
            gvt_BOOL:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                W.WriteBoolI8(pStrToBool(v.VArr.StrItems[i]));
            gvt_STRING:
              for i := 0 to v.VArr.StrItems.Count - 1 do
                 W.WriteStringU64(U8ToA(v.VArr.StrItems[i]));
                 //W.WriteStringU64(AnsiString(v.VArr.StrItems[i]));
          else
            raise EGGUF.Create('Array element type not supported');
          end;
        end
        else
        begin
          Exp := Int64(v.VArr.Count) * v.VArr.GetTypeSize;
          if Int64(Length(v.VArr.DatItems)) <> Exp then
            LogW('[GGUF-W] array payload size mismatch: count=%d x %d = %d bytes, buffer=%d bytes', [v.VArr.Count, v.VArr.GetTypeSize, Exp, Length(v.VArr.DatItems)]);

          W.WriteU64(UInt64(v.VArr.Count));
          if Length(v.VArr.DatItems) > 0 then
            W.WriteBuffer(@v.VArr.DatItems[0], Length(v.VArr.DatItems));
        end;
      end;
  else
    raise EGGUF.Create('Unsupported KV type in writer');
  end;
end;

procedure WriteTensorInfo(W: TBinWriter; T: TGGUFTensorInfo);
var
  d: Integer;
begin
  W.WriteStringU64(T.Name);
  W.WriteU32(Length(T.Dims));
  for d := 0 to Length(T.Dims)- 1 do
    W.WriteU64(T.Dims[d]);
  if T.IsConverted then
    W.WriteI32(Integer(T.TensorType))
  else
    W.WriteI32(Integer(T.TensorTypeOrg));
  W.WriteU64(T.Offset);
end;


procedure PackFP4Pair16ToGgml(const Src, Dst: PByte);
var Nib: array [0..15] of Byte; I, B: Integer;
begin
  if not FP4_PAIR_INTERLEAVE then begin Move(Src^, Dst^, 8); Exit; end;
  for I := 0 to 7 do begin B := Src[I]; Nib[2*I] := B and $0F; Nib[2*I+1] := B shr 4; end;
  for I := 0 to 7 do Dst[I] := Nib[I] or (Nib[I+8] shl 4);
end;

procedure PackFP4Pair32ToGgml(const Src, Dst: PByte);
var Nib: array [0..31] of Byte; I, B: Integer;
begin
  if not FP4_PAIR_INTERLEAVE then begin Move(Src^, Dst^, 16); Exit; end;
  for I := 0 to 15 do begin B := Src[I]; Nib[2*I] := B and $0F; Nib[2*I+1] := B shr 4; end;
  for I := 0 to 15 do Dst[I] := Nib[I] or (Nib[I+16] shl 4);
end;

{ Repack exact d'un nombre nv d'elements (nv multiple de QK_NVFP4) :
  payload 0.5 o/val + scales UE4M3 1o/16 -> blocks NVFP4 natifs (36o/64). }
procedure ConvertNVFP4_ST_To_NVFP4_Bulk(const Payload, Scales, Dst: PByte; n: Integer);
var I, S, NB: Integer; PB: PBlockNVFP4;
begin
  NB := n div QK_NVFP4; PB := PBlockNVFP4(Dst);
  for I := 0 to NB - 1 do
  begin
    Move(Scales[I*4], PB[I].d[0], 4);                      // 4 scales UE4M3 du super-bloc de 64
    for S := 0 to 3 do
      PackFP4Pair16ToGgml(Payload + ((I*QK_NVFP4 + S*QK_NVFP4_SUB) shr 1),
                          @PB[I].qs[S*QK_NV4_SUBH]);       // 4 sous-blocs de 16
  end;
end;

procedure ConvertMXFP4_ST_To_MXFP4_Bulk(const Payload, Scales, Dst: PByte; n: Integer);
var I, NB: Integer; PB: PBlockMXFP4;
begin
  NB := n div QK_MXFP4; PB := PBlockMXFP4(Dst);
  for I := 0 to NB - 1 do
  begin
    PB[I].e := Scales[I];                                  // scale E8M0 par bloc de 32
    PackFP4Pair32ToGgml(Payload + I*(QK_MXFP4 shr 1), @PB[I].qs[0]);
  end;
end;



function IsViewTensor(T: TGGUFTensorInfo): Boolean; inline;
begin
  Result := (T <> nil) and GGML_IsSTType(T.TensorTypeOrg);
end;

function ShouldSkipBlockScaleTensor(T: TGGUFTensorInfo): Boolean;
var
  S: string;
begin
  Result := False;
  if T = nil then
    Exit;

  if T.IsConverted then
    Exit;      // choix explicite : on respecte
  if not T.IsSafetensors then
    Exit;
  S := string(T.Name);
  // Le scale de BLOC source (F8_E4M3 par 16/32) est FONDU dans les blocks GGUF :
  Result := EndsText(WEIGHT_SUFFIX + SCALE_SUFFIX, S);
  // il n'est plus ecrit comme tensor GGUF.  '.weight.scale'
  // (le scale OUTER est '...name.scale', pas '...name.weight.scale')
end;

function EffectiveGGUFOutputTypeForWrite(T: TGGUFTensorInfo): Integer;
begin
  Result := -1; if T = nil then Exit;
  if GGML_IsSTType(T.TensorTypeOrg) then
  begin
    if T.IsConverted and (T.TensorType >= 0) and (not GGML_IsSTType(T.TensorType)) then
      Result := T.TensorType
    else
      Result := GGML_GgufTypeFromSTType(T.TensorTypeOrg);   // vue -> natif (NVFP4/MXFP4/Q8_0)
  end
  else if T.IsConverted and (T.TensorType >= 0) and (not GGML_IsSTType(T.TensorType)) then
    Result := T.TensorType
  else
    Result := T.TensorTypeOrg;
end;

function EffectiveGGUFOutputSizeForWrite(T: TGGUFTensorInfo): Int64;
var
  OT: Integer;
  S: string;
begin
  Result := 0;
  if T = nil then
    Exit;
  if T.IsMemData and cfg.NVFP4WriteOuterScale then
  begin
    S := string(T.Name);
    if EndsText(SCALE_SUFFIX, S) then
    begin
      Result := T.ByteSize;
      if Result <= 0 then
        Result := Length(T.FMemData);
    end;
    Exit;
  end;
  OT := EffectiveGGUFOutputTypeForWrite(T);
  if OT < 0 then
    Exit;
  if GGML_IsSTType(T.TensorTypeOrg) or T.IsConverted then
    Result := TGGUFTensorInfo.GetTensorDataSize(OT, T.Dims)
  else
    Result := T.ByteSizeOrg;
  if Result <= 0 then
    Result := T.ByteSize;
end;


// Conversion 'exacte' (repack octets) : seulement vue -> son natif FP4.
function CanWriteSafeViewExactly(T: TGGUFTensorInfo; OutType: Integer): Boolean;
begin
  Result := False;
  if (T = nil) or (not GGML_IsSTType(T.TensorTypeOrg)) then Exit;
  if T.IsTransposed then Exit;                 // scales non alignees si transpose
  if T.STScalesBlkFileName = '' then Exit;
  if Length(T.Dims) <= 0 then Exit;
  if T.TensorTypeOrg = GGML_TYPE_NVFP4_ST then
    Result := (OutType = GGML_TYPE_NVFP4) and (T.Dims[0] mod QK_NVFP4 = 0)
  else if T.TensorTypeOrg = GGML_TYPE_MXFP4_ST then
    Result := (OutType = GGML_TYPE_MXFP4) and (T.Dims[0] mod QK_MXFP4 = 0);
  // FP8_ST : JAMAIS exact (pas d'equivalent natif avec scale de bloc) -> requant Q8_0.
end;

// Le scale OUTER par expert n'est ecrit QUE si le poids cible est NVFP4
// (sinon la outer est cuite dans les poids par le requant).
function ShouldWriteOuterScale(idx: TDictionary<string, TGGUFTensorInfo>; T: TGGUFTensorInfo): Boolean;
var base, wName: string; wt: TGGUFTensorInfo;
begin
  Result := False;
  if (T = nil) or (not T.IsMemData) then Exit;
  if not EndsText(SCALE_SUFFIX, string(T.Name)) then Exit;
  if not cfg.NVFP4WriteOuterScale then Exit;
  base  := Copy(string(T.Name), 1, Length(string(T.Name)) - Length(SCALE_SUFFIX));
  wName := base + WEIGHT_SUFFIX;
  if (idx <> nil) and idx.TryGetValue(wName, wt) then
    Result := (EffectiveGGUFOutputTypeForWrite(wt) = GGML_TYPE_NVFP4)
  else
    Result := True;  // scale orphelin legitime -> on l'ecrit
end;



function EstimatePartTotalBytes(Part: TGGUFFile): UInt64;
var J: Integer; CurRel: UInt64; T: TGGUFTensorInfo; S: Int64;
    TIdx : TDictionary<string,TGGUFTensorInfo>;
begin
  TIdx := BuildGGUFTensorIndex(Part);
  Result := UInt64(Part.InitHeaderPartSizeBytes); CurRel := 0;
  for J := 0 to Part.Tensors.Count - 1 do
  begin
    T := TGGUFTensorInfo(Part.Tensors[J]);
    if ShouldSkipBlockScaleTensor(T) then Continue;
    if T.IsMemData and not ShouldWriteOuterScale(TIdx, T) then Continue;
    if Part.Alignment>0 then CurRel := UInt64(((CurRel + (Part.Alignment-1)) div Part.Alignment) * Part.Alignment);
    S := EffectiveGGUFOutputSizeForWrite(T);
    if S>0 then Inc(CurRel, UInt64(S));
  end;
  Result := Result + CurRel;
end;

function WillWriteTensor(T: TGGUFTensorInfo; idx: TDictionary<string, TGGUFTensorInfo>): Boolean;
var
  base, wName: string;
  wt: TGGUFTensorInfo;
begin
  Result := (T <> nil) and T.Keep;
  if not Result then Exit;
  if ShouldSkipBlockScaleTensor(T) then Exit(False);
  // Mode bake : ne PAS écrire le tensor .scale synthétique
  if (not cfg.NVFP4WriteOuterScale) and T.IsMemData and EndsText(SCALE_SUFFIX, string(T.Name)) then
  begin
    LogI('[NVFP4-BAKE] "%s" ignoré (outer fondu dans les blocs)', [string(T.Name)]);
    Exit(False);
  end;
end;

/// Construit LA liste des tensors à écrire, en garantissant l'unicité des noms.
function BuildOutputPlan(Model: TGGUFFile; out Plan: TList; idx: TDictionary<string, TGGUFTensorInfo>): Integer;
var
  seen: TDictionary<string, Byte>;
  i: Integer; T: TGGUFTensorInfo;
begin
  Plan := TList.Create;
  seen := TDictionary<string, Byte>.Create();
  Result := 0;
  try
    for i := 0 to Model.Tensors.Count - 1 do
    begin
      T := TGGUFTensorInfo(Model.Tensors[i]);
      if not WillWriteTensor(T, idx) then Continue;
      if seen.ContainsKey(string(T.Name)) then
      begin
        Inc(Result);
        LogW('[GGUF-W] nom de tensor DOUBLON ignoré à l''écriture : %s (gardé le 1er)', [string(T.Name)]);
        Continue;
      end;
      seen.Add(string(T.Name), 0);
      Plan.Add(T);
    end;
  finally
    seen.Free;
  end;
end;




function WriteSingleFile(const Model: TGGUFFile; const DstFile: string; PartNo, PartTot: Integer; IsMetaPart: Boolean; BaseDoneBytes, JobTotalBytes: Int64; ACancelFlag: PBoolean; OnProgress: TOnSaveProgressEvent): Int64;
const
  PROG_MIN_MS = 120;
var
  W: TBinWriter;
  Dst: TFileStream;
  i, J, WriteIdx, TotalTensors, KVsCount, DupIgnored: Integer;
  T: TGGUFTensorInfo;
  KV: TGGUFKeyValue;
  TIdx : TDictionary<string,TGGUFTensorInfo>;
  Plan: TList;
  OutType : Integer;
  CurrOffset: UInt64;
  TensorDataStartDst, TargetPos: Int64;
  Buf: TBytes;
  TensorDone, TensorSize, PadN, n2: Int64;
  LastProgTick: UInt64;
  SW: TStopwatch;
  EstPart: Int64;
  SrcStreams: TDictionary<string, TFileStream>;
  SrcStream: TFileStream;
  SrcFile: string;
  Rows, Cols, QK, SrcRowBytes1, DstRowBytes1, RowsPerChunk, TotSrcSize, ColsX: Int64;
  SrcData, DstData: TBytes;
  ToRead, ReadN, CurBufPos, CurSrcPos, RowsX, SrcRowBytesX, DstRowBytesX: Int64;

  procedure Fire(AKind: TProgressKind; ATensorIdx: Integer; ADone, ATot: Int64; const AName: string = '');
  var
    Info: TProgressInfo;
  begin
    if not Assigned(OnProgress) then
      Exit;
    Info := NewProgress(AKind);
    FillProgressBase(Info, PartNo, PartTot, IsMetaPart, BaseDoneBytes + Dst.Position, JobTotalBytes, DstFile);
    Info.TensorIdx := ATensorIdx;
    Info.TensorTotal := TotalTensors;
    Info.TensorBytesDone := ADone;
    Info.TensorBytesTotal := ATot;
    Info.PartBytes := Dst.Position;
    Info.Msg := AName;
    OnProgress(Info);
  end;

  // Conversion d'UNE vue *_ST en consommant le TTensorReader (pas de lecture manuelle ici).
  function WriteView(T: TGGUFTensorInfo; OutType: Integer): Int64;
  var
    R: TTensorReader;
    exact: Boolean;
    alignTarget: Int64;
    idx, nv, dstRow: Int64;
    D: TBytes;
    LPT: UInt64;
  begin
    Result := 0;
    LPT := 0;
    exact := CanWriteSafeViewExactly(T, OutType);
    if exact then
      alignTarget := IfThen1(T.TensorTypeOrg = GGML_TYPE_NVFP4_ST, Int64(QK_NVFP4), Int64(QK_MXFP4))
    else
    begin
      alignTarget := GGML_BlockElems(OutType);
      if alignTarget <= 0 then
        alignTarget := 1;
      if GGML_TypeIsQuant(OutType) and (T.Dims[0] mod alignTarget <> 0) then
        raise EGGUF.CreateFmt('%s : Cols(%d) non multiple du bloc %s(%d)', [string(T.Name), T.Dims[0], GGMLTypeToStr(OutType), alignTarget]);
    end;

    R := TTensorReader.CreateEx(T, exact, True);     // Raw si exact, NoSim sinon
    try
      if not R.Ok then
        raise EGGUF.Create('Reader KO vue ' + string(T.Name));
      if not AlignMaxBE([R], alignTarget) then
        raise EGGUF.Create('Align KO vue ' + string(T.Name));
      R.SetOutScale(1.0);
      idx := 0;
      while idx < T.TotElems do
      begin
        if Assigned(ACancelFlag) and ACancelFlag^ then
          Exit;
        if not R.ReadAt(idx) then
          raise EGGUF.CreateFmt('Vue %s : EOF a l''elem %d', [string(T.Name), idx]);
        nv := R.Valid;
        if nv <= 0 then
          Break;
        dstRow := TGGUFTensorInfo.GetRowSize(OutType, nv);
        SetLength(D, dstRow);
        if exact then
        begin
          if T.TensorTypeOrg = GGML_TYPE_NVFP4_ST then
            ConvertNVFP4_ST_To_NVFP4_Bulk(R.RawPayload, R.RawScales, @D[0], nv)
          else
            ConvertMXFP4_ST_To_MXFP4_Bulk(R.RawPayload, R.RawScales, @D[0], nv);
        end
        else
        begin
          // NoSim => F32Data = bloc sans outer. La cible requant doit porter
          // la valeur REELLE -> multiplier par outer[expert] avant Quant.
          {if (Length(T.OuterScalesValues) > 0) and (T.TotElems > 0) then
            ApplyExpertScaleArr(R.F32Data, nv, R.BlockBase, T.OuterScalesValues, T.TotElems div Length(T.OuterScalesValues));
            } // vue : F32Data est déjà la valeur réelle (outer incluse par la déquant ST)
          Quant(R.F32Data, @D[0], nv, OutType, T.UseImpl, T.RmseType);
        end;
        Dst.WriteBuffer(D[0], dstRow);
        TensorDone := TensorDone + dstRow;
        if (GetTickCount64 - LPT >= PROG_MIN_MS) or ((TensorSize > 0) and (TensorDone >= TensorSize)) then
        begin
          LPT := GetTickCount64;
          Fire(pkTensorProg, WriteIdx, TensorDone, TensorSize, string(T.Name));
        end;
        Inc(idx, nv);
      end;
      Result := TensorDone;
    finally
      R.Free;
    end;
  end;

    { Écrit un tensor dont la CIBLE est NVFP4 et le SOURCE n'est PAS NVFP4/vue.
    - outer[] lu depuis le .scale synthetise (PrepareNVFP4OuterScalesForTarget)
    - passe 2 : TTensorReader (NoSim) -> FF32 = valeur SOURCE reelle
    - pre-echellage FLOAT : buf = source * (1/outer[expert])   (PAS de Byte/Round !)
    - Quant -> NVFP4. Le .scale est ecrit separement (IsMemData), pas ici. }
  function WriteNVFP4TargetFromNonViewSource(T: TGGUFTensorInfo; OutType: Integer): Int64;
  var
    Outer: TArrayOfSingle;
    recip: array of Single;     // 1/outer par expert
    R: TTensorReader;
    epe, nexp, idx, base, j, nv, nvq, dstRow: Int64;
    buf: array of Single;       // <<< FLOATS, plus TBytes
    DstData: TBytes;
    LPT: UInt64;
  begin
    Result := 0;
    LPT := 0;

    // outer depuis le .scale synthetise (ou deja present)
    if (T.OuterScaleTensor <> nil) then
      Outer := GetOuterScaleValues(T.OuterScaleTensor)
    else
      Outer := nil;

    nexp := ExpertCountForTensor(T);
    epe  := ElemsPerExpertForTensor(T);
    if epe <= 0 then
      raise EGGUF.Create('ElemsPerExpert<=0 pour ' + string(T.Name));

    // recip = 1/outer ; outer<=0/NaN -> 1.0 (expert nul : 0*1=0, pas d'erreur)
    SetLength(recip, nexp);
    if Length(Outer) = nexp then
      for j := 0 to nexp - 1 do
        if (Outer[j] <> 0) and not IsNan(Outer[j]) then
          recip[j] := 1.0 / Outer[j]
        else
          recip[j] := 1.0
    else
    begin
      LogW('[NVFP4] %s : .scale absent/incoherent (%d vs %d) -> outer=1 (UE4M3 peut saturer)',
        [string(T.Name), Length(Outer), nexp]);
      for j := 0 to nexp - 1 do recip[j] := 1.0;
    end;

    if (Length(T.Dims) = 0) or (T.Dims[0] mod QK_NVFP4 <> 0) then
      raise EGGUF.CreateFmt('%s : Cols non multiple de 64 pour NVFP4', [string(T.Name)]);

    // Passe 2 : lecture = 100% reader (NoSim -> FF32 pur du SOURCE, sans outer cuite)
    R := TTensorReader.CreateEx(T, False, True);   // Raw=False, NoSim=True
    try
      if not R.Ok then raise EGGUF.Create('Reader KO (NVFP4 target) ' + string(T.Name));
      if not AlignMaxBE([R], QK_NVFP4) then raise EGGUF.Create('Align KO ' + string(T.Name));
      R.SetOutScale(1.0);                          // outer = .scale ; user-scale ignore a l'ecriture

      SetLength(buf, R.MaxBE);                     // <<< R.MaxBE FLOATS (4*MaxBE octets)
      idx := 0;
      while idx < T.TotElems do
      begin
        if Assigned(ACancelFlag) and ACancelFlag^ then Exit;
        if not R.ReadAt(idx) then Break;
        nv := R.Valid; if nv <= 0 then Break;
        nvq := (nv div QK_NVFP4) * QK_NVFP4;       // NVFP4 : multiple de 64
        base := R.BlockBase;                       // index GLOBAL du 1er element du bloc

        // pre-echellage en FLOAT (le + important : aucun Byte/Round)
        for j := 0 to nvq - 1 do
          buf[j] := R.F32Data[j] * recip[(base + j) div epe];

        dstRow := TGGUFTensorInfo.GetRowSize(OutType, nvq);
        SetLength(DstData, dstRow);
        Quant(@buf[0], @DstData[0], nvq, OutType, T.UseImpl, T.RmseType);
        Dst.WriteBuffer(DstData[0], dstRow);

        TensorDone := TensorDone + dstRow;         // var de WriteSingleFile, capturee
        if (GetTickCount64 - LPT >= PROG_MIN_MS) or ((TensorSize > 0) and (TensorDone >= TensorSize)) then
        begin
          LPT := GetTickCount64;
          Fire(pkTensorProg, WriteIdx, TensorDone, TensorSize, string(T.Name));
        end;
        Inc(idx, nvq);
      end;
      Result := TensorDone;
    finally
      R.Free;
    end;
  end;

  { Écrit un tensor dont la CIBLE est NVFP4 (source vue OU non-vue, hors NVFP4 natif).
    - cfg.NVFP4WriteOuterScale = True  : weights = reel/outer + tensor .scale ecrit.
    - cfg.NVFP4WriteOuterScale = False : "bake" — weights = reel, AUCUN .scale.
      Pas de repli : si le reel sort de la gamme UE4M3 (<2^-9 ou >448*6), un LogW
      est emis a la fin du tensor.
    Le reader (NoSim) fournit la valeur REELLE. }
  function WriteNVFP4Generic(T: TGGUFTensorInfo; OutType: Integer; NVFP4WriteOuterScale: Boolean): Int64;
  var
    Outer: TArrayOfSingle;
    recip: array of Single;
    R: TTensorReader;
    epe, nexp, idx, base, j, nv, nvq, dstRow: Int64;
    buf: array of Single;
    DstData: TBytes;
    LPT: UInt64;
    amax, amaxSeen: Single;
    nOut, nUnder: Integer;
  const
    UE4M3_MIN: Single = 0.001953125;      // 2^-9, plus petit code UE4M3 non nul
  begin
    Result := 0;
    LPT := 0;
    nOut := 0; nUnder := 0; amaxSeen := 0;

    if (T.OuterScaleTensor <> nil) then
      Outer := GetOuterScaleValues(T.OuterScaleTensor)
    else
      Outer := T.OuterScalesValues;

    nexp := ExpertCountForTensor(T);
    epe := ElemsPerExpertForTensor(T);
    if epe <= 0 then
      raise EGGUF.Create('ElemsPerExpert<=0 pour ' + string(T.Name));
    if (nexp > 1) and (Length(Outer) = 1) then
      epe := T.TotElems;   // scale globale : tout le tenseur = 1 expert

    if (Length(T.Dims) = 0) or (T.Dims[0] mod QK_NVFP4 <> 0) then
      raise EGGUF.CreateFmt('%s : Cols non multiple de 64 pour NVFP4', [string(T.Name)]);

    // recip = 1/outer seulement en mode .scale ; 1.0 en mode bake.
    SetLength(recip, nexp);
    if (NVFP4WriteOuterScale) and (Length(Outer) = nexp) then
      for j := 0 to nexp - 1 do
        if (Outer[j] <> 0) and not IsNan(Outer[j]) then
          recip[j] := 1.0 / Outer[j]
        else
          recip[j] := 1.0
    else
    begin
      if (Length(Outer) <> nexp) and (nexp > 1) then
        LogW('[NVFP4] %s : .scale absent/incoherent (%d vs %d) en mode .scale -> outer=1',
          [string(T.Name), Length(Outer), nexp]);
      for j := 0 to nexp - 1 do
        recip[j] := 1.0;
    end;

    R := TTensorReader.CreateEx(T, False, True);  // NoSim = valeur REELLE
    try
      if not R.Ok then
        raise EGGUF.Create('Reader KO (NVFP4) ' + string(T.Name));
      if not AlignMaxBE([R], QK_NVFP4) then
        raise EGGUF.Create('Align KO ' + string(T.Name));
      R.SetOutScale(1.0);

      SetLength(buf, R.MaxBE);
      idx := 0;
      while idx < T.TotElems do
      begin
        if Assigned(ACancelFlag) and ACancelFlag^ then Exit;
        if not R.ReadAt(idx) then Break;
        nv := R.Valid;
        if nv <= 0 then Break;
        nvq := (nv div QK_NVFP4) * QK_NVFP4;
        base := R.BlockBase;

        amax := 0;
        if recip[0] = 1.0 then
          for j := 0 to nvq - 1 do
          begin
            buf[j] := R.F32Data[j];
            if Abs(buf[j]) > amax then amax := Abs(buf[j]);
          end
        else
          for j := 0 to nvq - 1 do
          begin
            buf[j] := R.F32Data[j] * recip[(base + j) div epe];
            if Abs(buf[j]) > amax then amax := Abs(buf[j]);
          end;

        if not NVFP4WriteOuterScale then
        begin
          if amax > 448.0 * 6.0 then Inc(nOut)
          else if (amax > 0) and (amax < UE4M3_MIN) then Inc(nUnder);
          if amax > amaxSeen then amaxSeen := amax;
        end;

        dstRow := TGGUFTensorInfo.GetRowSize(OutType, nvq);
        SetLength(DstData, dstRow);
        Quant(@buf[0], @DstData[0], nvq, OutType, T.UseImpl, T.RmseType);
        Dst.WriteBuffer(DstData[0], dstRow);

        TensorDone := TensorDone + dstRow;
        if (GetTickCount64 - LPT >= PROG_MIN_MS) or ((TensorSize > 0) and (TensorDone >= TensorSize)) then
        begin
          LPT := GetTickCount64;
          Fire(pkTensorProg, WriteIdx, TensorDone, TensorSize, string(T.Name));
        end;
        Inc(idx, nvq);
      end;
      Result := TensorDone;
    finally
      R.Free;
      if (not NVFP4WriteOuterScale) and (nOut + nUnder > 0) then
        LogW('[NVFP4] %s : BAKE (pas de .scale) -> %d bloc(s) hors gamme UE4M3' +
          ' (sature=%d, sous-normaux/zero=%d, |max|=%.3g) : perte de precision assumee',
          [string(T.Name), nOut + nUnder, nOut, nUnder, amaxSeen]);
    end;
  end;

begin
  Result := 0;
  if not Assigned(Model) then
  begin
    LogE('[GGUF-W] WriteSingleFile called with nil model', []);
    Exit;
  end;

  SW := TStopwatch.StartNew;

  TIdx := BuildGGUFTensorIndex(Model);
  // On compte les tensors reellement ecrits (sauts : scale de bloc fondu / scale outer non requis).
  DupIgnored := BuildOutputPlan(Model, Plan, TIdx);   // ← source unique de vérité
  TotalTensors := Plan.Count;                        // ← header = ce qu'on va VRAIMENT écrire

  EstPart := Int64(EstimatePartTotalBytes(Model));
  LogN('[GGUF-W] >>> part %d/%d "%s"%s | %d tensors ecrits (%d declares) | %d KVs | align=%d | est=%s', [PartNo, PartTot, ExtractFileName(DstFile), IfThen1(IsMetaPart, ' (meta)', ''), TotalTensors, Model.Tensors.Count, Model.KVs.Count, Model.Alignment, FormatBytes2f(EstPart)]);

  SetLength(Buf, CREAD_WRITE_SIZE + 1);
  SrcStreams := TDictionary<string, TFileStream>.Create;   // seulement pour copie/requant GGML natif
  try
    Dst := TFileStream.Create(DstFile, fmCreate);
    try
      W := TBinWriter.Create(Dst);
      try
        Fire(pkHeader, 0, 0, 0);

        KVsCount := 0;
        for i := 0 to Model.KVs.Count - 1 do
          if TGGUFKeyValue(Model.KVs[i]).Keep then
            Inc(KVsCount);

        W.WriteU32(MAGIC_GGUF);
        W.WriteU32(Model.Version);
        W.WriteU64(UInt64(TotalTensors));
        W.WriteU64(UInt64(KVsCount));

        for i := 0 to Model.KVs.Count - 1 do
        begin
          KV := TGGUFKeyValue(Model.KVs[i]);
          if KV.Keep then
          begin
            W.WriteStringU64(KV.Key);
            WriteKVValue(W, KV.Val);
          end;
          if Assigned(ACancelFlag) and ACancelFlag^ then
            Exit;
        end;

        // ---- Metadonnees des tensors ----
        CurrOffset := 0;
        WriteIdx := 0;
        for i := 0 to Plan.Count - 1 do
        begin
          T := TGGUFTensorInfo(Plan[i]);

          Inc(WriteIdx);

          OutType := EffectiveGGUFOutputTypeForWrite(T);
          if (OutType < 0) or GGML_IsSTType(OutType) then
            raise EGGUF.CreateFmt('%s : type de sortie invalide (%s)', [string(T.Name), GGMLTypeToStr(OutType)]);

          W.WriteStringU64(T.Name);
          W.WriteU32(Length(T.Dims));
          for J := 0 to Length(T.Dims) - 1 do
            W.WriteU64(T.Dims[J]);
          if (Model.Alignment > 0) and (CurrOffset mod Model.Alignment <> 0) then
            CurrOffset := CurrOffset + (Model.Alignment - (CurrOffset mod Model.Alignment));
          T.Offset := CurrOffset;
          W.WriteI32(OutType);
          W.WriteU64(T.Offset);
          Inc(CurrOffset, EffectiveGGUFOutputSizeForWrite(T));

          if Assigned(ACancelFlag) and ACancelFlag^ then
            Exit;
        end;

        W.PadToAlignment(Model.Alignment, 0);
        TensorDataStartDst := W.Position;

        // ---- Donnees ----
        WriteIdx := 0;
        for i := 0 to Plan.Count - 1 do
        begin
          if Assigned(ACancelFlag) and ACancelFlag^ then
            Exit;
          T := TGGUFTensorInfo(Plan[i]);
          if ShouldSkipBlockScaleTensor(T) then
            Continue;
          if T.IsMemData and not ShouldWriteOuterScale(TIdx, T) then
            Continue;
          Inc(WriteIdx);

          TensorSize := EffectiveGGUFOutputSizeForWrite(T);
          TensorDone := 0;
          LastProgTick := GetTickCount64;
          Fire(pkTensorStart, WriteIdx, 0, TensorSize, string(T.Name));

          TargetPos := TensorDataStartDst + Int64(T.Offset);
          W.PadToAlignment(Model.Alignment, 0);
          if W.Position <> TargetPos then
          begin
            LogE('[GGUF-W] OFFSET DRIFT "%s": exp=%d got=%d | off=%d size=%d srcSize=%d', [string(T.Name), TargetPos, W.Position, T.Offset, TensorSize, T.ByteSizeOrg]);
            raise EGGUF.Create(Format('Offset drift on %s', [string(T.Name)]));
          end;

          // (a) donnees porteues en RAM : le .scale outer F32 [experts]
          if T.IsMemData then
          begin
            if Length(T.FMemData) <> TensorSize then
              raise EGGUF.Create(Format('%s : MemData=%d attendu=%d', [string(T.Name), Length(T.FMemData), TensorSize]));
            Dst.WriteBuffer(T.FMemData[0], TensorSize);
            Fire(pkTensorProg, WriteIdx, TensorSize, TensorSize, string(T.Name));
            Continue;
          end;


          // (b) cible NVFP4 (source vue non-exacte OU non-vue) : Generic
          // (b')   cible NVFP4 depuis vue = repack bit-exact UNIQUEMENT si on
          //         ecrit le .scale (sinon l'outer serait perdue par le repack)
          OutType := EffectiveGGUFOutputTypeForWrite(T);
          if (OutType = GGML_TYPE_NVFP4) and (T.TensorTypeOrg <> GGML_TYPE_NVFP4) then
          begin
            if IsViewTensor(T) and cfg.NVFP4WriteOuterScale //
            and CanWriteSafeViewExactly(T, OutType) then
              TensorDone := WriteView(T, OutType)
            else
              TensorDone := WriteNVFP4Generic(T, OutType, cfg.NVFP4WriteOuterScale);
            if Assigned(ACancelFlag) and ACancelFlag^ then
              Exit;
            if (TensorSize > 0) and (TensorDone < TensorSize) then
            begin
              PadN := TensorSize - TensorDone;
              FillChar(Buf[0], Min(PadN, Length(Buf)), 0);
              while PadN > 0 do
              begin
                n2 := Min(PadN, Length(Buf));
                Dst.WriteBuffer(Buf[0], n2);
                Dec(PadN, n2);
                Inc(TensorDone, n2);
              end;
            end;
            if TensorSize > 0 then
              Fire(pkTensorProg, WriteIdx, TensorSize, TensorSize, string(T.Name));
            Continue;
          end;

          // (c) vue -> autre cible (MXFP4 exact, Q8_0 requant, etc.)
          if IsViewTensor(T) then
          begin
            TensorDone := WriteView(T, OutType);
            if Assigned(ACancelFlag) and ACancelFlag^ then
              Exit;
            if (TensorSize > 0) and (TensorDone < TensorSize) then
            begin
              PadN := TensorSize - TensorDone;
              FillChar(Buf[0], Min(PadN, Length(Buf)), 0);
              while PadN > 0 do
              begin
                n2 := Min(PadN, Length(Buf));
                Dst.WriteBuffer(Buf[0], n2);
                Dec(PadN, n2);
                Inc(TensorDone, n2);
              end;
            end;
            if TensorSize > 0 then
              Fire(pkTensorProg, WriteIdx, TensorSize, TensorSize, string(T.Name));
            Continue;
          end;

          // (d) copie brute (non converti, pas une vue)
          var NeedConv := T.IsConverted or (T.TensorType <> T.TensorTypeOrg);
          if not NeedConv then
          begin
            if T.IsTransposed and (T.TransposFile <> '') and FileExists(T.TransposFile) then
            begin
              SrcFile := T.TransposFile;
            end
            else
              SrcFile := T.SourceFile;
            if (SrcFile = '') then
              raise Exception.Create('Tenseur "' + string(T.Name) + '" sans source.');
            if not SrcStreams.TryGetValue(SrcFile, SrcStream) then
            begin
              SrcStream := TFileStream.Create(SrcFile, fmOpenRead or fmShareDenyWrite);
              SrcStreams.Add(SrcFile, SrcStream);
            end;
            if T.IsTransposed and (T.TransposFile <> '') then
              SrcStream.Position := 0
            else
              SrcStream.Position := T.TensorDataFilePos + T.SourceOffset;
            ToRead := TensorSize;
            while ToRead > 0 do
            begin
              if Assigned(ACancelFlag) and ACancelFlag^ then
                Exit;
              ReadN := Min(ToRead, Int64(Length(Buf)));
              ReadN := SrcStream.Read(Buf[0], Integer(ReadN));
              if ReadN <= 0 then
                raise EGGUF.CreateFmt('Lecture prematuree sur %s', [string(T.Name)]);
              Dst.WriteBuffer(Buf[0], ReadN);
              Dec(ToRead, ReadN);
              TensorDone := TensorDone + ReadN;
              if (GetTickCount64 - LastProgTick >= PROG_MIN_MS) or ((TensorSize > 0) and (TensorDone >= TensorSize)) then
              begin
                LastProgTick := GetTickCount64;
                Fire(pkTensorProg, WriteIdx, TensorDone, TensorSize, string(T.Name));
              end;
            end;
          end
          else
          begin
            // (e) GGML natif -> GGML natif : ConvertTensorData (pas de vues ici)
            if T.IsTransposed and (T.TransposFile <> '') and FileExists(T.TransposFile) then
            begin
              SrcFile := T.TransposFile;
            end
            else
              SrcFile := T.SourceFile;
            if SrcFile = '' then
              raise Exception.Create('Tenseur "' + string(T.Name) + '" sans source.');
            if not SrcStreams.TryGetValue(SrcFile, SrcStream) then
            begin
              SrcStream := TFileStream.Create(SrcFile, fmOpenRead or fmShareDenyWrite);
              SrcStreams.Add(SrcFile, SrcStream);
            end;
            if T.IsTransposed and (T.TransposFile <> '') then
              SrcStream.Position := 0
            else
              SrcStream.Position := T.TensorDataFilePos + T.SourceOffset;

            Cols := T.Dims[0];
            Rows := 1;
            for J := 1 to Length(T.Dims) - 1 do
              Rows := Rows * T.Dims[J];
            if (Rows <= 0) or (Cols <= 0) then
              raise EGGUF.Create('Dimensions invalides ' + string(T.Name));
            if GGML_TypeIsQuant(T.TensorType) then
            begin
              QK := GGML_BlockElems(T.TensorType);
              if Cols mod QK <> 0 then
                raise Exception.Create(string(T.Name) + ': Cols non multiple de ' + IntToStr(QK));
            end;

            SrcRowBytes1 := TGGUFTensorInfo.GetRowSize(T.TensorTypeOrg, Cols);
            DstRowBytes1 := TGGUFTensorInfo.GetRowSize(T.TensorType, Cols);
            if (SrcRowBytes1 <= 0) or (DstRowBytes1 <= 0) then
              raise EGGUF.Create('Taille de ligne invalide ' + string(T.Name));
            RowsPerChunk := Max(1, CREAD_WRITE_SIZE div Max(1, SrcRowBytes1));
            if RowsPerChunk > Rows then
              RowsPerChunk := Rows;
            SrcRowBytesX := RowsPerChunk * SrcRowBytes1;
            DstRowBytesX := RowsPerChunk * DstRowBytes1;
            TotSrcSize := SrcRowBytes1 * Rows;
            ColsX := RowsPerChunk * Cols;
            SetLength(SrcData, SrcRowBytesX);
            SetLength(DstData, DstRowBytesX);
            CurSrcPos := 0;
            while CurSrcPos < TotSrcSize do
            begin
              if Assigned(ACancelFlag) and ACancelFlag^ then
                Exit;
              if TotSrcSize - CurSrcPos > SrcRowBytesX then
                ToRead := SrcRowBytesX
              else
              begin
                ToRead := TotSrcSize - CurSrcPos;
                RowsX := ToRead div SrcRowBytes1;
                if RowsX <= 0 then
                  raise EGGUF.CreateFmt('Truncated source for %s', [string(T.Name)]);
                DstRowBytesX := RowsX * DstRowBytes1;
                ColsX := RowsX * Cols;
              end;
              CurBufPos := 0;
              while ToRead > 0 do
              begin
                ReadN := Min(ToRead, Int64(Length(Buf)));
                ReadN := SrcStream.Read(Buf[0], Integer(ReadN));
                if ReadN <= 0 then
                  raise Exception.Create('EOF ' + string(T.Name));
                Move(Buf[0], SrcData[CurBufPos], ReadN);
                Inc(CurBufPos, ReadN);
                Dec(ToRead, ReadN);
              end;
              CurSrcPos := CurSrcPos + CurBufPos;
              if not ConvertTensorData(SrcData, T.TensorTypeOrg, T.TensorType, 1, ColsX, DstData, T.UseImpl, T.RmseType, nil) then
                raise Exception.Create('Conversion echouee ' + string(T.Name));
              Dst.WriteBuffer(DstData[0], Integer(DstRowBytesX));
              if TensorSize > 0 then
                TensorDone := Min(TensorDone + DstRowBytesX, TensorSize)
              else
                Inc(TensorDone, DstRowBytesX);
              if (GetTickCount64 - LastProgTick >= PROG_MIN_MS) or ((TensorSize > 0) and (TensorDone >= TensorSize)) then
              begin
                LastProgTick := GetTickCount64;
                Fire(pkTensorProg, WriteIdx, TensorDone, TensorSize, string(T.Name));
              end;
            end;
          end;

          if (TensorSize > 0) and (TensorDone < TensorSize) then
          begin
            LogW('[GGUF-W] "%s" complete de %s (zeros) -> %s', [string(T.Name), FormatBytes2f(TensorDone), FormatBytes2f(TensorSize)]);
            PadN := TensorSize - TensorDone;
            FillChar(Buf[0], Min(PadN, Length(Buf)), 0);
            while PadN > 0 do
            begin
              n2 := Min(PadN, Length(Buf));
              Dst.WriteBuffer(Buf[0], n2);
              Dec(PadN, n2);
              Inc(TensorDone, n2);
            end;
          end;
          if TensorSize > 0 then
            Fire(pkTensorProg, WriteIdx, TensorSize, TensorSize, string(T.Name));
        end;
      finally
        W.Free;
      end;
      Result := Dst.Position;
      LogN('[GGUF-W] <<< part %d/%d written: %s (est %s, delta %+d) | %s', [PartNo, PartTot, FormatBytes2f(Result), FormatBytes2f(EstPart), Result - EstPart, FormatDurationMs(SW.ElapsedMilliseconds)]);
    finally
      Dst.Free;
      try
        for SrcStream in SrcStreams.Values do
          SrcStream.Free;
      except
      end;
    end;
  finally
    SrcStreams.Free;
    TIdx.Free;
    Plan.Free;
  end;
end;

class procedure TGGUFWriter.SaveAs(const Model: TGGUFFile; const BaseOut: string; MaxBytesPerPart: Int64;
  DoSeparateMeta: Boolean; OnProgress: TOnSaveProgressEvent; ACancelFlag: PBoolean);
var
  Parts: TObjectList;
  i, PartCount: Integer;
  CurPart: TGGUFFile;
  BaseNoExt, OutName: string;
  estMax, ActualPartBytes: Int64;
  Cancelled: Boolean;
  TotalJob, CumDone: Int64;
  Info: TProgressInfo;

  function CheckCancel: Boolean;
  begin
    Result := Assigned(ACancelFlag) and ACancelFlag^;
    if Result and not Cancelled then
    begin
      Cancelled := True;
      if Assigned(OnProgress) then
      begin
        Info := NewProgress(pkCancelled);
        FillProgressBase(Info, 0, 0, False, CumDone, TotalJob, BaseOut);
        OnProgress(Info);
      end;
    end;
  end;

  procedure FireJob(AKind: TProgressKind; ADone, ATotal: Int64; APartNo, APartTot, APartBytes: Int64;
    const ASourceFile: string = '');
  begin
    if not Assigned(OnProgress) then
      Exit;

    Info := NewProgress(AKind);
    FillProgressBase(Info, APartNo, APartTot, False, ADone, ATotal, ASourceFile);
    Info.TensorTotal := Model.Tensors.Count;
    Info.PartBytes := APartBytes;
    OnProgress(Info);
  end;

begin
  if not Assigned(Model) then
    Exit;
  Cancelled := False;

  LogN('[SPLIT] SaveAs "%s" | split=%s | metaSeparate=%s | %d tensors | est %s', //
    [ExtractFileName(BaseOut), IfThen1(MaxBytesPerPart <= 0, 'single file', //
    FormatBytes2f(MaxBytesPerPart)), sStrBool(DoSeparateMeta), Model.Tensors.Count, //
    FormatBytes2f(Int64(EstimatePartTotalBytes(Model)))]);


  // CAS FICHIER UNIQUE
  if MaxBytesPerPart <= 0 then
  begin
    TotalJob := Int64(EstimatePartTotalBytes(Model));
    CumDone := 0;

    ActualPartBytes := WriteSingleFile(Model, BaseOut, 1, 1, False, 0, TotalJob, ACancelFlag, OnProgress);
    if CheckCancel then
      Exit;

    Inc(CumDone, ActualPartBytes);
    if CumDone < TotalJob then
      CumDone := TotalJob;

    FireJob(pkPartDone, CumDone, TotalJob, 1, 1, ActualPartBytes, BaseOut);
    FireJob(pkDone, TotalJob, TotalJob, 1, 1, ActualPartBytes, BaseOut);
    Exit;
  end;

  // CAS MULTI-PARTS
  Parts := TObjectList.Create(True);
  try
    CurPart := Model.CloneMetaOnly;
    CurPart.InitHeaderPartSizeBytes := Model.InitHeaderPartSizeBytes;

    if DoSeparateMeta then
    begin
      if CheckCancel then
        Exit;
      Parts.Add(CurPart);
      CurPart := nil;
      CurPart := Model.CloneVersionOnly;
    end;

    for i := 0 to Model.Tensors.Count - 1 do
    begin
      if CheckCancel then
        Exit;

      CurPart.Tensors.Add(TGGUFTensorInfo(Model.Tensors[i]).Clone);

      if (CurPart.Tensors.Count > 1) and (EstimatePartTotalBytes(CurPart) > UInt64(MaxBytesPerPart)) then
      begin
        LogD('[SPLIT] part closed after %d tensors (%s > %s)', //
          [CurPart.Tensors.Count - 1, FormatBytes2f(Int64(EstimatePartTotalBytes(CurPart))), //
          FormatBytes2f(MaxBytesPerPart)]);
        CurPart.Tensors.Delete(CurPart.Tensors.Count - 1);
        if CurPart.Tensors.Count = 0 then
        begin
         //LogE('[SPLIT] tensor "%s" alone (%s) exceeds the part limit %s', //
          //   [string(TGGUFTensorInfo(Model.Tensors[i]).Name)...]);
          CurPart.Free; CurPart := nil;
          raise EGGUF.Create('Un tenseur dépasse MaxBytesPerPart');
        end;   // todo ! ...

        Parts.Add(CurPart);
        CurPart := Model.CloneVersionOnly;
        CurPart.Tensors.Add(TGGUFTensorInfo(Model.Tensors[i]).Clone);
      end;
    end;

    if CheckCancel then
      Exit;

    if CurPart.Tensors.Count > 0 then
      Parts.Add(CurPart)
    else
      CurPart.Free;

    PartCount := Parts.Count;
    BaseNoExt := ChangeFileExt(Trim(BaseOut), '');

    TotalJob := 0;
    for i := 0 to Parts.Count - 1 do
      Inc(TotalJob, Int64(EstimatePartTotalBytes(TGGUFFile(Parts[i]))));

    if TotalJob <= 0 then
      TotalJob := 1;

    CumDone := 0;

    for i := 0 to Parts.Count - 1 do
    begin
      if CheckCancel then
        Break;

      TGGUFFile(Parts[i]).SetKV_U16('split.count', PartCount);
      TGGUFFile(Parts[i]).SetKV_U16('split.no', i);
      TGGUFFile(Parts[i]).SetKV_I32('split.tensors.count', Model.Tensors.Count);

      //TGGUFFile(Parts[i]).SetKV_U32('split.count', PartCount);
      //TGGUFFile(Parts[i]).SetKV_U32('split.no', i);
      //llama_model_load: error loading model: key split.count has wrong type u32 but expected type u16
      //TGGUFFile(Parts[i]).SetKV_U32('split.tensors.count', Model.Tensors.Count);
      //E llama_model_load: error loading model: key split.tensors.count has wrong type u32 but expected type i32

      OutName := Format('%s-%0.5d-of-%0.5d.gguf', [BaseNoExt, i + 1, PartCount]);
      estMax := Int64(EstimatePartTotalBytes(TGGUFFile(Parts[i])));

      ActualPartBytes := WriteSingleFile(TGGUFFile(Parts[i]), OutName, i + 1, PartCount, (DoSeparateMeta and (i = 0)),
        CumDone, TotalJob, ACancelFlag, OnProgress);

      Inc(CumDone, ActualPartBytes);
      if (estMax > 0) and (ActualPartBytes > estMax + Model.Alignment * 2) then
        LogW('[SPLIT] part %d wrote %s but %s estimated (delta %+d)',  //
          [i + 1, FormatBytes2f(ActualPartBytes), FormatBytes2f(estMax), ActualPartBytes - estMax])
      else if (MaxBytesPerPart > 0) and (ActualPartBytes > MaxBytesPerPart) then
        LogW('[SPLIT] part %d EXCEEDS the requested limit: %s > %s',  //
          [i + 1, FormatBytes2f(ActualPartBytes), FormatBytes2f(MaxBytesPerPart)]);

      LogD('[SPLIT] part %d/%d "%s": %d tensors, %s',   //
        [i + 1, PartCount, ExtractFileName(OutName), TGGUFFile(Parts[i]).Tensors.Count, FormatBytes2f(ActualPartBytes)]);

      if CheckCancel then
      begin
        LogW('[GGUF-W] cancel requested at part ? (cumulative %s of %s) - output will be deleted', //
          [FormatBytes2f(CumDone), FormatBytes2f(TotalJob)]);
        Break;
      end;

      FireJob(pkPartDone, CumDone, TotalJob, i + 1, PartCount, ActualPartBytes, OutName);
    end;

    if not Cancelled then
      FireJob(pkDone, TotalJob, TotalJob, PartCount, PartCount, 0, BaseOut);

  finally
    //if CurPart <> nil then CurPart.Free;
    Parts.Free;
  end;
end;

procedure WriteHeaderAndInfos(Model: TGGUFFile; const DstFile: string; out TensorDataStartDst: Int64);
var
  Dst: TFileStream;
  W: TBinWriter;
  i: Integer;
begin
  Dst := TFileStream.Create(DstFile, fmCreate);
  try
    W := TBinWriter.Create(Dst);
    try
      W.WriteU32(MAGIC_GGUF);
      W.WriteU32(Model.Version);
      W.WriteU64(UInt64(Model.Tensors.Count));
      W.WriteU64(UInt64(Model.KVs.Count));
      for i := 0 to Model.KVs.Count - 1 do
      begin
        W.WriteStringU64(TGGUFKeyValue(Model.KVs[i]).Key);
        WriteKVValue(W, TGGUFKeyValue(Model.KVs[i]).Val);
      end;
      for i := 0 to Model.Tensors.Count - 1 do
        WriteTensorInfo(W, TGGUFTensorInfo(Model.Tensors[i]));
      W.PadToAlignment(Model.Alignment, 0);
      TensorDataStartDst := Dst.Position;
    finally
      W.Free;
    end;
  finally
    Dst.Free;
  end;
end;

end.
