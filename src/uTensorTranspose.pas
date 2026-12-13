unit uTensorTranspose;

interface

uses
  Classes, SysUtils, Generics.Collections, uGGUFModel, uGGUFTypes, uGGMLTypes, uMath, uBinIO, uLog, uGgmlQuants,
  System.SyncObjs, System.Threading; // Nécessaire pour TParallel et Max;  System.Math

type
  TProgressProc = reference to procedure(AProgress: Integer);

  TTransposeEngine = class
  private
    FCriticalSection: TCriticalSection;
  public
    constructor Create;
    destructor Destroy; override;
    class function GetModelTmpFileName(const ModelFileName, TensorName: string): string; static;
    class procedure SetTransposDims(var T: TGGUFTensorInfo);
    class procedure ExecuteTransposition1(const T: TGGUFTensorInfo; const SourceStream: TStream;
      const ModelFileName: string; const OnProgress: TProgressProc = nil); static;
    class procedure ExecuteTransposition2(const T: TGGUFTensorInfo; const SourceStream: TStream;
      const ModelFileName: string; const OnProgress: TProgressProc = nil); static;

    class procedure ExecuteTranspositionFP4(const T: TGGUFTensorInfo; const SourceStream: TStream;
                               const ModelFileName: string; const OnProgress: TProgressProc = nil);
  end;

implementation

constructor TTransposeEngine.Create;
begin
  inherited;
  FCriticalSection := TCriticalSection.Create;
end;

destructor TTransposeEngine.Destroy;
begin
  FCriticalSection.Free;
  inherited;
end;

class function TTransposeEngine.GetModelTmpFileName(const ModelFileName: string; const TensorName: string): string;
var
  ModelName, BaseDir: string;
begin
  BaseDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'tmp';
  ModelName := ChangeFileExt(ExtractFileName(ModelFileName), '');
  Result := IncludeTrailingPathDelimiter(BaseDir + PathDelim + ModelName);
  if not DirectoryExists(Result) then
    ForceDirectories(Result);
  Result := Result + TensorName + '_transposed.bin';
end;

class procedure TTransposeEngine.SetTransposDims(var T: TGGUFTensorInfo);
var Temp: Int64;
begin
  // 3D MoE : on échange UNIQUEMENT les 2 premières dims (cols<->rows),
  // la dim 2 (=experts) ne bouge PAS. La transposition se fait PAR EXPERT.
  if T.NDims = 3 then
  begin
    T.IsTransposed := not T.IsTransposed;
    Temp := T.Dims[0]; T.Dims[0] := T.Dims[1]; T.Dims[1] := Temp;
    T.Cols := T.Dims[0];
    T.Rows := T.Dims[1] * T.Dims[2];     // rows agrège (out*experts) comme avant
    Exit;
  end;

  if T.NDims = 2 then                    // 2D classique : comportement conservé
  begin
    T.IsTransposed := not T.IsTransposed;
    Temp := T.Rows; T.Rows := T.Cols; T.Cols := Temp;
    Temp := T.Dims[0]; T.Dims[0] := T.Dims[1]; T.Dims[1] := Temp;
  end;
end;


class procedure TTransposeEngine.ExecuteTransposition1(const T: TGGUFTensorInfo; const SourceStream: TStream;
  const ModelFileName: string; const OnProgress: TProgressProc = nil);
var
  Rows, Cols, TotalElems: Int64;
  I, J: Integer;
  SrcF32, DstF32: TArray<Single>;
  SrcRaw, DstRaw: TArray<Byte>;
  TmpPath: string;
  fStream: TFileStream;
  ProgressStep: Integer;
  TotalBytes: Int64;
  UseDLL: Boolean;
begin
  if not Assigned(T) or (T.NDims < 2) or (T.TotElems <= 0) then
    raise Exception.Create('Tenseur invalide pour transposition.');

  UseDLL := (T.UseImpl = 0) or (T.UseImpl = 2);
  Cols := T.Dims[0];
  Rows := T.Dims[1];
  TotalElems := Rows * Cols;

  TotalBytes := T.ByteSizeOrg;
  if TotalBytes <= 0 then
    TotalBytes := TGGUFTensorInfo.GetTensorDataSize(T.TensorTypeOrg, T.Dims);

  // ÉTAPE 1 : LECTURE ET DÉQUANTIFICATION
  SourceStream.Position := T.TensorDataFilePos + T.SourceOffset;

  SetLength(SrcRaw, TotalBytes);
  try
    SourceStream.ReadBuffer(SrcRaw[0], TotalBytes);

    SetLength(SrcF32, TotalElems);
    // On convertit de Raw -> F32
    DeQuant(@SrcRaw[0], @SrcF32[0], TotalElems, T.TensorTypeOrg, UseDLL);
  finally
    // On vide SrcRaw IMMÉDIATEMENT après la déquantification
    SetLength(SrcRaw, 0);
  end;

  // ÉTAPE 2 : TRANSPOSITION
  try
    SetLength(DstF32, TotalElems);
    ProgressStep := Max(1, Rows div 100);

    for I := 0 to Rows - 1 do
    begin
      for J := 0 to Cols - 1 do
      begin
        // Transposition mathématique
        DstF32[J * Rows + I] := SrcF32[I * Cols + J];
      end;

      if Assigned(OnProgress) and ((I mod ProgressStep = 0) or (I = Rows - 1)) then
        OnProgress((I + 1) * 100 div Rows);
    end;
  finally
    // On vide SrcF32 IMMÉDIATEMENT après la transposition
    SetLength(SrcF32, 0);
  end;

  // ÉTAPE 3 : RE-QUANTIFICATION ET ÉCRITURE
  try
    SetLength(DstRaw, TotalBytes);
    // On convertit de F32 (transposé) -> Raw
    Quant(@DstF32[0], @DstRaw[0], TotalElems, T.TensorTypeOrg, T.UseImpl, T.RmseType);
  finally
    // On vide DstF32 IMMÉDIATEMENT après la quantification
    SetLength(DstF32, 0);
  end;

  // ÉTAPE 4 : SAUVEGARDE ---
  TmpPath := GetModelTmpFileName(ModelFileName, string(T.NameOrg));
  fStream := TFileStream.Create(TmpPath, fmCreate);
  try
    fStream.WriteBuffer(DstRaw[0], TotalBytes);
  finally
    fStream.Free;
    // On vide le dernier buffer
    SetLength(DstRaw, 0);
  end;
end;

class procedure TTransposeEngine.ExecuteTransposition2(const T: TGGUFTensorInfo; const SourceStream: TStream;
  const ModelFileName: string; const OnProgress: TProgressProc = nil);
var
  Rows, Cols, TotalElems: Int64;
  SrcF32, DstF32: TArray<Single>;
  SrcRaw, DstRaw: TArray<Byte>;
  TmpPath: string;
  fStream: TFileStream;
  TotalBytes: Int64;
  BlockSize: Integer;
  UseDLL: Boolean;
const
  BLOCK_SIZE = 32; // Taille du bloc pour optimiser le cache L1/L2
begin
  if not Assigned(T) or (T.NDims < 2) or (T.TotElems <= 0) then
    raise Exception.Create('Tenseur invalide pour transposition.');

  UseDLL := (T.UseImpl = 0) or (T.UseImpl = 2);

  Cols := T.Dims[0];
  Rows := T.Dims[1];
  TotalElems := Rows * Cols;

  TotalBytes := T.ByteSizeOrg;
  if TotalBytes <= 0 then
    TotalBytes := TGGUFTensorInfo.GetTensorDataSize(T.TensorTypeOrg, T.Dims);

  // 1. Lecture du flux
  SourceStream.Position := T.TensorDataFilePos + T.SourceOffset;
  SetLength(SrcRaw, TotalBytes);
  SourceStream.ReadBuffer(SrcRaw[0], TotalBytes);

  // 2. Déquantification
  SetLength(SrcF32, TotalElems);
  DeQuant(@SrcRaw[0], @SrcF32[0], TotalElems, T.TensorTypeOrg, UseDLL);

  // Libération précoce de SrcRaw pour gagner de la place
  SetLength(SrcRaw, 0);
  SrcRaw := nil;

  // 3. Transposition par blocs (Tiled Transpose) + Parallélisme
  SetLength(DstF32, TotalElems);
  BlockSize := BLOCK_SIZE;

  // On traite la matrice par blocs de 32x32 pour rester dans le cache CPU
  TParallel.For(0, (Rows - 1) div BlockSize,
    procedure(BI: Integer)
    var
      I, J, Bjj, IEnd, JEnd: Integer;
      RowStart, ColStart: Integer;
    begin
      RowStart := BI * BlockSize;
      IEnd := Min(RowStart + BlockSize, Integer(Rows));

      for Bjj := 0 to (Cols - 1) div BlockSize do
      begin
        ColStart := Bjj * BlockSize;
        JEnd := Min(ColStart + BlockSize, Cols);

        // Transposition du bloc local
        for I := RowStart to IEnd - 1 do
        begin
          for J := ColStart to JEnd - 1 do
          begin
            // L'écriture est maintenant plus "locale" dans le cache
            DstF32[J * Rows + I] := SrcF32[I * Cols + J];
          end;
        end;
      end;
    end);

  if Assigned(OnProgress) then
    OnProgress(100);

  // 4. Re-quantification
  SetLength(DstRaw, TotalBytes);
  Quant(@DstF32[0], @DstRaw[0], TotalElems, T.TensorTypeOrg, T.UseImpl, T.RmseType);

  // 5. Écriture
  TmpPath := GetModelTmpFileName(ModelFileName, string(T.NameOrg));
  fStream := TFileStream.Create(TmpPath, fmCreate);
  try
    fStream.WriteBuffer(DstRaw[0], TotalBytes);
  finally
    fStream.Free;
  end;
end;


{ Transpose brute d'une data FP4 (U8/I8 : 2 valeurs par octet) pour un tenseur MoE 3D.
  En entrée : grille par expert [rows][cols] de demi-octets, cols contiguës.
  En sortie : grille par expert [cols][rows], rows contiguës.
  (in == out ici, donc la shape finale est identique -> compatible GGUF.) }
class procedure TTransposeEngine.ExecuteTranspositionFP4(
  const T: TGGUFTensorInfo; const SourceStream: TStream;
  const ModelFileName: string; const OnProgress: TProgressProc = nil);
var
  experts, inW, outW, inBytesPerRow, expertBytes, inElems, outElems: Int64;
  src, dst: TBytes;
  e, r, c, rb, cb, halfIn, halfOut: Int64;
  b: Byte;
  TmpPath: string; fs: TFileStream;
begin
  if (T = nil) or (T.NDims <> 3) then Exit;
  // dims AVANT transpose : Dims[0]=cols(=in), Dims[1]=rows(=out par expert), Dims[2]=experts
  inW := T.Dims[0]; outW := T.Dims[1]; experts := T.Dims[2];
  inElems := inW * outW;                     // valeurs FP4 par expert (contigu)
  expertBytes := inElems div 2;              // octets par expert (2 FP4/octet)
  inBytesPerRow := inW div 2;                // octets d'1 ligne d'in

  SourceStream.Position := T.TensorDataFilePos + T.SourceOffset;
  SetLength(src, expertBytes * experts);
  SourceStream.ReadBuffer(src[0], Length(src));

  SetLength(dst, Length(src));
  halfIn := inW div 2; halfOut := outW div 2;
  for e := 0 to experts - 1 do
    for r := 0 to outW - 1 do
      for c := 0 to inW - 1 do
      begin
        // lit le demi-octet (r,c) dans src ; écrit en (c,r) dans dst
        rb := e * expertBytes + r * inBytesPerRow + (c div 2);
        b := src[rb];
        if (c and 1) = 0 then b := b and $0F else b := (b shr 4) and $0F;
        cb := e * expertBytes + c * (outW div 2) + (r div 2);   // dst : [in][out], out contigu
        if (r and 1) = 0 then
          dst[cb] := (dst[cb] and $F0) or b
        else
          dst[cb] := (dst[cb] and $0F) or (b shl 4);
      end;

  TmpPath := GetModelTmpFileName(ModelFileName, string(T.NameOrg));
  fs := TFileStream.Create(TmpPath, fmCreate);
  try fs.WriteBuffer(dst[0], Length(dst)); finally fs.Free; end;
  if Assigned(OnProgress) then OnProgress(100);
end;


end.
